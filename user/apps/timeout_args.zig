//! Userspace timeout argument parsing. Pure value conversion rejects
//! overflow and sub-nanosecond input before creating a child or any files.

const std = @import("std");
const mem = std.mem;

/// Runtime limits in nanoseconds. Zero time disables the initial timer.
pub const Options = struct {
    duration: u64,
    grace: u64 = std.time.ns_per_s,
    signal: u32 = 15,
    preserve: bool = false,
    group: bool = false,
    cpu: bool = false,
    verbose: bool = false,
    command: usize,
};

const decimal = @import("signal_arg.zig").decimal;
const signal = @import("signal_arg.zig").signal;

fn duration(arg: []const u8) !u64 {
    var value = arg;
    var scale: u64 = std.time.ns_per_s;
    for ([_][]const u8{ "ms", "s", "m", "h" }, [_]u64{ std.time.ns_per_ms, std.time.ns_per_s, std.time.ns_per_min, std.time.ns_per_hour }) |unit, ns| {
        if (!mem.endsWith(u8, value, unit)) continue;
        value = value[0 .. value.len - unit.len];
        scale = ns;
        break;
    }
    const dot = mem.indexOfScalar(u8, value, '.') orelse return std.math.mul(u64, try decimal(value), scale);
    const whole = if (dot == 0) 0 else try decimal(value[0..dot]);
    const fraction = value[dot + 1 ..];
    if (fraction.len > 9) return error.InvalidNumber;
    var divisor: u64 = 1;
    for (fraction) |_| divisor *= 10;
    const sub = @as(u128, try decimal(fraction)) * scale;
    if (sub % divisor != 0) return error.InvalidNumber;
    return std.math.add(u64, try std.math.mul(u64, whole, scale), @intCast(sub / divisor));
}

/// Parse options through the duration. Leave command arguments untouched.
pub fn parse(args: []const [:0]const u8) !Options {
    var result = Options{ .duration = 0, .command = 0 };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        } else if (mem.eql(u8, arg, "-v") or mem.eql(u8, arg, "--verbose")) {
            result.verbose = true;
        } else if (mem.eql(u8, arg, "-g") or mem.eql(u8, arg, "--group")) {
            result.group = true;
        } else if (mem.eql(u8, arg, "--cpu")) {
            result.cpu = true;
        } else if (mem.eql(u8, arg, "--preserve-status")) {
            result.preserve = true;
        } else if (mem.eql(u8, arg, "-k") or mem.eql(u8, arg, "--kill-after")) {
            i += 1;
            if (i == args.len) return error.MissingArgument;
            result.grace = try duration(args[i]);
        } else if (mem.eql(u8, arg, "-s") or mem.eql(u8, arg, "--signal")) {
            i += 1;
            if (i == args.len) return error.MissingArgument;
            result.signal = try signal(args[i]);
        } else break;
    }
    if (i + 1 >= args.len or args[i + 1].len == 0) return error.MissingArgument;
    result.duration = try duration(args[i]);
    result.command = i + 1;
    return result;
}

test "deadline units and fractions are exact without floating point" {
    const t = std.testing;
    try t.expectEqual(0, try duration("0"));
    try t.expectEqual(1, try duration("0.000000001s"));
    try t.expectEqual(10_500_000, try duration("10.5ms"));
    try t.expectEqual(500_000_000, try duration(".5"));
    try t.expectEqual(75_000_000_000, try duration("1.25m"));
    try t.expectEqual(5_400_000_000_000, try duration("1.5h"));
    try t.expectEqual(std.math.maxInt(u64), try duration("18446744073.709551615"));
    try t.expectError(error.Overflow, duration("18446744073.709551616"));
    try t.expectError(error.Overflow, duration("18446744074s"));
}

test "timeout preserves the child's arguments and accepts signal names" {
    const t = std.testing;
    const options = try parse(&.{ "timeout", "-v", "-k", "50ms", "--preserve-status", "-s", "SIGINT", "--", "10", "app", "-v" });
    try t.expectEqual(9, options.command);
    try t.expectEqual(2, options.signal);
    try t.expect(options.verbose and options.preserve);
    try t.expectEqual(50_000_000, options.grace);
    try t.expectEqual(15, (try parse(&.{ "timeout", "0", "app" })).signal);
    try t.expect(!(try parse(&.{ "timeout", "1", "app", "--group" })).group);
    try t.expect((try parse(&.{ "timeout", "--group", "1", "app" })).group);
    try t.expectEqual(9, try signal("KILL"));
    try t.expectEqual(64, try signal("64"));
}

test "a CPU budget keeps an elapsed grace period and respects the argument boundary" {
    const t = std.testing;
    const options = try parse(&.{ "timeout", "--cpu", "-g", "-k", "30ms", ".5", "workers" });
    try t.expect(options.cpu and options.group);
    try t.expectEqual(30_000_000, options.grace);
    try t.expectEqual(500_000_000, options.duration);
    try t.expect(!(try parse(&.{ "timeout", "1", "workers", "--cpu" })).cpu);
    try t.expectError(error.MissingArgument, parse(&.{ "timeout", "--cpu", "1" }));
}

test "reject malformed durations, unknown signals and missing operands" {
    const t = std.testing;
    for ([_][]const u8{ "", ".", "1.", "-1", "1..2", "2msx", "3_0", "0.0000001ms" }) |bad|
        try t.expectError(error.InvalidNumber, duration(bad));
    try t.expectError(error.MissingArgument, parse(&.{ "timeout", "-k" }));
    try t.expectError(error.MissingArgument, parse(&.{ "timeout", "1s" }));
    try t.expectError(error.InvalidSignal, signal("65"));
    try t.expectError(error.InvalidSignal, signal("0"));
    try t.expectError(error.InvalidNumber, signal("SIGUNKNOWN"));
}
