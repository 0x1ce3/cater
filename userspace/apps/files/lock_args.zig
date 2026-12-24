//! Userspace flock syntax. No allocation or opens during validation.
//! All command tokens and paths borrow the caller's argument storage.

const std = @import("std");
const eq = std.mem.eql;

/// Whole-file mode or operation on a byte range of the description.
pub const Mode = enum { shared, exclusive, unlock };
/// Parse before creating the lock file so an invalid command has no effect.
pub const Plan = struct {
    mode: Mode = .exclusive,
    ofd: bool = false,
    start: i64 = 0,
    length: i64 = 0,
    conflict: u8 = 1,
    timeout: ?u64 = null,
    no_fork: bool = false,
    close: bool = false,
    fd: ?i32 = null,
    path: ?[:0]const u8 = null,
    shell: bool = false,
    command: usize = 0,
};

/// Bound the retry interval before converting microseconds to nanoseconds.
pub fn retryNanos(micros: u64) i64 {
    const delay: i64 = @intCast(@min(5000, micros));
    return delay * std.time.ns_per_us;
}

test "timed lock retry converts after widening the bounded interval" {
    try std.testing.expectEqual(0, retryNanos(0));
    try std.testing.expectEqual(1000, retryNanos(1));
    try std.testing.expectEqual(4999000, retryNanos(4999));
    try std.testing.expectEqual(5000000, retryNanos(std.math.maxInt(u64)));
}

fn number(comptime T: type, arg: []const u8) !T {
    if (arg.len == 0) return error.InvalidNumber;
    for (arg) |c| if (!std.ascii.isDigit(c)) return error.InvalidNumber;
    return std.fmt.parseInt(T, arg, 10);
}

fn option(arg: []const u8, short: []const u8, long: []const u8) bool {
    return eq(u8, arg, short) or eq(u8, arg, long);
}

/// Options stop at the path or descriptor. Later tokens belong to the child.
pub fn parse(args: []const [:0]const u8) !Plan {
    var result: Plan = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len == 0 or arg[0] != '-') break;
        if (option(arg, "-s", "--shared")) {
            result.mode = .shared;
        } else if (option(arg, "-x", "--exclusive") or eq(u8, arg, "-e")) {
            result.mode = .exclusive;
        } else if (option(arg, "-u", "--unlock")) {
            result.mode = .unlock;
        } else if (option(arg, "-n", "--nonblock")) {
            result.timeout = 0;
        } else if (option(arg, "-F", "--no-fork")) {
            result.no_fork = true;
        } else if (option(arg, "-o", "--close")) {
            result.close = true;
        } else if (eq(u8, arg, "--fcntl")) {
            result.ofd = true;
        } else {
            i += 1;
            if (i == args.len) return error.MissingValue;
            if (option(arg, "-E", "--conflict-exit-code")) {
                result.conflict = try number(u8, args[i]);
            } else if (option(arg, "-w", "--wait") or eq(u8, arg, "--timeout")) {
                result.timeout = try @import("cater").command.duration.parse(args[i]);
            } else if (eq(u8, arg, "--start") or eq(u8, arg, "--length")) {
                result.ofd = true;
                const n = try number(i64, args[i]);
                if (eq(u8, arg, "--start")) result.start = n else result.length = n;
            } else return error.InvalidOption;
        }
    }
    if (i >= args.len or args[i].len == 0) return error.MissingTarget;
    if (result.no_fork and result.close) return error.InvalidMode;
    if (result.length > 0 and result.start > std.math.maxInt(i64) - (result.length - 1))
        return error.RangeOverflow;
    if (i + 1 == args.len) {
        if (result.no_fork or result.close) return error.InvalidMode;
        result.fd = try number(i32, args[i]);
        return result;
    }
    if (result.mode == .unlock) return error.InvalidMode;
    result.path = args[i];
    i += 1;
    if (option(args[i], "-c", "--command")) {
        result.shell = true;
        i += 1;
        if (i + 1 != args.len) return error.InvalidCommand;
    }
    result.command = i;
    return result;
}

test "flock separates the lock target from child options" {
    const t = std.testing;
    const range = try parse(&.{ "flock", "-s", "--start", "9", "--length", "7", "-w", "5ms", "--", "-name", "ls", "-n" });
    try t.expect(range.ofd and range.mode == .shared);
    try t.expectEqual(9, range.start);
    try t.expectEqual(7, range.length);
    try t.expectEqual(5_000_000, range.timeout.?);
    try t.expectEqualStrings("-name", range.path.?);
    try t.expectEqual(10, range.command);
    const fd = try parse(&.{ "flock", "-n", "-E", "15", "4" });
    try t.expectEqual(4, fd.fd.?);
    try t.expectEqual(0, fd.timeout.?);
    try t.expectEqual(15, fd.conflict);
    try t.expect((try parse(&.{ "flock", "-o", "lock", "-c", "echo ok" })).shell);
}

test "flock rejects conflicting modes and invalid numbers before open" {
    const t = std.testing;
    try t.expectError(error.InvalidMode, parse(&.{ "flock", "-o", "-F", "gate", "ls" }));
    try t.expectError(error.InvalidCommand, parse(&.{ "flock", "gate", "-c" }));
    try t.expectError(error.InvalidNumber, parse(&.{ "flock", "--length", "-1", "gate", "ls" }));
    try t.expectError(error.InvalidNumber, parse(&.{ "flock", "1a" }));
    try t.expectError(error.RangeOverflow, parse(&.{ "flock", "--start", "9223372036854775807", "--length", "2", "gate", "ls" }));
}
