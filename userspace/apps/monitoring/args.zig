//! Userspace monitoring options and display arithmetic. Validate all
//! operands before collecting data. Keep rates integer-only in U-mode.

const std = @import("std");
const mem = std.mem;
const number = @import("cater").command.number;

/// Sampling defaults. Unset count means continuous only on a foreground tty.
pub const Options = struct {
    batch: bool = false,
    memory: bool = false,
    cores: bool = false,
    pid: ?u32 = null,
    count: ?u32 = null,
    limit: ?u32 = null,
    delay_ms: u32 = 1000,
};

fn positive(arg: []const u8) !u32 {
    const value = try number.decimal(arg);
    if (value == 0 or value > std.math.maxInt(i32)) return error.Usage;
    return @intCast(value);
}

/// Convert seconds or an explicit millisecond interval without truncation.
pub fn interval(arg: []const u8) !u32 {
    const ms = if (mem.endsWith(u8, arg, "ms"))
        try number.decimal(arg[0 .. arg.len - 2])
    else
        try number.scaled(if (mem.endsWith(u8, arg, "s")) arg[0 .. arg.len - 1] else arg, 1000);
    if (ms == 0 or ms > std.math.maxInt(i32)) return error.Usage;
    return @intCast(ms);
}

/// Parse top options, including combined batch and iteration flags.
pub fn parse(argv: []const [:0]const u8) !Options {
    var out: Options = .{};
    var delay_set = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |flag, after| {
            switch (flag) {
                'b' => out.batch = true,
                '1' => out.cores = true,
                'm' => out.memory = true,
                'n', 'd', 'p', 'l' => {
                    const value = if (after < arg.len) arg[after..] else operand: {
                        i += 1;
                        if (i == argv.len) return error.Usage;
                        break :operand argv[i];
                    };
                    switch (flag) {
                        'n' => {
                            if (out.count != null) return error.Usage;
                            out.count = try positive(value);
                        },
                        'd' => {
                            if (delay_set) return error.Usage;
                            delay_set = true;
                            out.delay_ms = try interval(value);
                        },
                        'p' => {
                            if (out.pid != null) return error.Usage;
                            const pid = try number.decimal(value);
                            out.pid = std.math.cast(u31, pid) orelse return error.Usage;
                        },
                        'l' => {
                            if (out.limit != null) return error.Usage;
                            out.limit = try positive(value);
                        },
                        else => unreachable,
                    }
                    break;
                },
                else => return error.Usage,
            }
        }
    }
    return out;
}

/// Return tenths of a percent. A multithreaded task can exceed one CPU.
pub fn percent(part: u64, total: u64) u64 {
    if (total == 0) return 0;
    const result = (@as(u128, part) * 1000 + total / 2) / total;
    return @intCast(@min(result, std.math.maxInt(u64)));
}

/// Convert an interval delta to a per-second rate.
pub fn perSecond(delta: u64, us: u64) u64 {
    if (us == 0) return 0;
    return @intCast(@min((@as(u128, delta) * 1_000_000 + us / 2) / us, std.math.maxInt(u64)));
}

test "top accepts compact and separate flags and an explicit self filter" {
    const t = std.testing;
    const cfg = try parse(&.{ "top", "-b1mn2", "-p", "0", "-d.025", "-l7" });
    try t.expect(cfg.batch and cfg.memory and cfg.cores);
    try t.expectEqual(2, cfg.count.?);
    try t.expectEqual(0, cfg.pid.?);
    try t.expectEqual(7, cfg.limit.?);
    try t.expectEqual(25, cfg.delay_ms);
    try t.expectEqual(1250, try interval("1.25s"));
    try t.expectEqual(100, try interval("100ms"));
}

test "top rejects duplicate, zero and overflowing operands" {
    for ([_][:0]const u8{ "-n0", "-p-3", "-d", "0", "-l0", "-d0.0001", "-d0", "-n2147483648", "-?", "-p2147483648" }) |bad| {
        _ = parse(&.{ "top", bad }) catch continue;
        return error.AcceptedInvalidArgument;
    }
    try std.testing.expectError(error.Usage, parse(&.{ "top", "-n1", "-n2" }));
    try std.testing.expectError(error.Usage, parse(&.{ "top", "-d1", "-d2" }));
}

test "monitor percentages and per-second rates handle overflow and empty deltas" {
    const t = std.testing;
    try t.expectEqual(0, percent(1, 0));
    try t.expectEqual(333, percent(1, 3));
    try t.expectEqual(4000, percent(100_000, 25_000));
    try t.expectEqual(1000, percent(std.math.maxInt(u64), std.math.maxInt(u64)));
    try t.expectEqual(0, perSecond(20, 0));
    try t.expectEqual(33, perSecond(10, 300_000));
    try t.expectEqual(std.math.maxInt(u64), perSecond(std.math.maxInt(u64), 1));
}

/// Apportion whole or fractional percentages by largest remainder. The
/// four CPU buckets add up to the requested scale for any nonempty sample.
pub fn shares(parts: [4]u64, scale: u32) [4]u32 {
    var total: u128 = 0;
    for (parts) |value| total += value;
    var result: [4]u32 = @splat(0);
    if (total == 0) return result;
    var fractions: [4]u128 = undefined;
    var left = scale;
    for (parts, 0..) |value, i| {
        const product = @as(u128, value) * scale;
        result[i] = @intCast(product / total);
        left -= result[i];
        fractions[i] = product % total;
    }
    while (left != 0) : (left -= 1) {
        var best: usize = 0;
        for (fractions, 0..) |remainder, i| {
            if (remainder > fractions[best]) best = i;
        }
        fractions[best] = 0;
        result[best] += 1;
    }
    return result;
}

test "balanced CPU rounding sums to a hundred even when every share is fractional" {
    const t = std.testing;
    try t.expectEqual([4]u32{ 1, 0, 1, 98 }, shares(.{ 9, 0, 15, 976 }, 100));
    try t.expectEqual([4]u32{ 334, 333, 333, 0 }, shares(.{ 1, 1, 1, 0 }, 1000));
    try t.expectEqual([4]u32{ 0, 0, 0, 0 }, shares(@splat(0), 100));
    try t.expectEqual([4]u32{ 25, 25, 25, 25 }, shares(@splat(std.math.maxInt(u64)), 100));
}

/// Select one wired or message source or all registered devices.
pub const IrqOptions = struct {
    source: ?u32 = null,
    count: u32 = 1,
    delay_ms: u32 = 1000,
};

/// Require explicit iteration counts so a pipeline always terminates.
pub fn parseIrq(argv: []const [:0]const u8) !IrqOptions {
    var source: ?u32 = null;
    var delay: ?u32 = null;
    var count: ?u32 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 2) {
        const flag = argv[i];
        if (i + 1 == argv.len) return error.Usage;
        const value = argv[i + 1];
        if (mem.eql(u8, flag, "-i") and source == null) {
            source = try positive(value);
            if (!@import("cater_abi").native.validIrqSelector(source.?)) return error.Usage;
        } else if (mem.eql(u8, flag, "-d") and delay == null) {
            delay = try interval(value);
        } else if (mem.eql(u8, flag, "-n") and count == null) {
            count = try positive(value);
        } else return error.Usage;
    }
    return .{ .source = source, .count = count orelse if (delay != null) @as(u32, 2) else 1, .delay_ms = delay orelse 1000 };
}

test "IRQ sampling rejects duplicate, incomplete and out-of-range operands" {
    const t = std.testing;
    const opts = try parseIrq(&.{ "irqstat", "-i", "10", "-n", "3", "-d", "0.05" });
    try t.expectEqual(10, opts.source.?);
    try t.expectEqual(50, opts.delay_ms);
    try t.expectEqual(3, opts.count);
    try t.expectEqual(2, (try parseIrq(&.{ "irqstat", "-d", "100ms" })).count);
    try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-i", "0" }));
    try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-i", "2048" }));
    if (mem.eql(u8, @import("cater_abi").machine, "aarch64")) {
        try t.expectEqual(8192, (try parseIrq(&.{ "irqstat", "-i", "8192" })).source.?);
    } else {
        try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-i", "8192" }));
    }
    try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-i", "65536" }));
    try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-n", "1", "-n", "2" }));
    try t.expectError(error.Usage, parseIrq(&.{ "irqstat", "-d" }));
}
