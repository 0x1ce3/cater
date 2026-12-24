//! Userspace resource limit syntax. Parse a full pair before invoking
//! the kernel, so malformed input cannot install one side of a limit.

const std = @import("std");
const decimal = @import("cater").command.number.decimal;

/// Missing halves preserve the caller's previous value.
pub const Pair = struct {
    soft: ?u64 = null,
    hard: ?u64 = null,
};

fn number(s: []const u8) !u64 {
    if (std.mem.eql(u8, s, "unlimited")) return std.math.maxInt(u64);
    return decimal(s);
}

/// Parse a common ceiling or two independently optional bounds.
pub fn pair(s: []const u8) !Pair {
    const sep = std.mem.indexOfScalar(u8, s, ':') orelse {
        const value = try number(s);
        return .{ .soft = value, .hard = value };
    };
    if (s.len == 1) return error.InvalidNumber;
    const soft = if (sep == 0) null else try number(s[0..sep]);
    const hard = if (sep + 1 == s.len) null else try number(s[sep + 1 ..]);
    if (soft != null and hard != null and soft.? > hard.?) return error.Inverted;
    return .{ .soft = soft, .hard = hard };
}

test "prlimit separates omitted values from zero and infinity" {
    const t = std.testing;
    try t.expectEqual(Pair{ .soft = 0, .hard = 0 }, try pair("0"));
    try t.expectEqual(Pair{ .soft = 7 }, try pair("7:"));
    try t.expectEqual(Pair{ .hard = 100 }, try pair(":100"));
    try t.expectEqual(Pair{ .soft = 9, .hard = std.math.maxInt(u64) }, try pair("9:unlimited"));
    try t.expectEqual(try pair("unlimited"), try pair("18446744073709551615"));
}

test "prlimit rejects invalid pairs before a command can run" {
    const t = std.testing;
    for ([_][]const u8{ "", ":", "::", "1::2", "-1", "+2", "1K", " 1", "2:3:4" }) |s|
        try t.expectError(error.InvalidNumber, pair(s));
    try t.expectError(error.Overflow, pair("18446744073709551616"));
    try t.expectError(error.Inverted, pair("7:3"));
}
