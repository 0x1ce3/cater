//! Userspace scheduling syntax. Parse every numeric argument before
//! changing a target. No argument is converted through an unsigned wrap.

const std = @import("std");
const decimal = @import("cater").command.number.decimal;
const mem = std.mem;

/// Signed nice adjustments and absolute values. The kernel clamps the latter.
pub fn value(text: []const u8) !i32 {
    const minus = mem.startsWith(u8, text, "-");
    const skip = minus or mem.startsWith(u8, text, "+");
    const magnitude = try decimal(text[@intFromBool(skip)..]);
    const max: u64 = std.math.maxInt(i32);
    if (magnitude > max + @as(u64, @intFromBool(minus))) return error.Overflow;
    const n: i64 = @intCast(magnitude);
    return @intCast(if (minus) -n else n);
}

/// Unsigned argument that fits a positive PID or static priority.
pub fn id(text: []const u8) !u32 {
    const n = try decimal(text);
    if (n > std.math.maxInt(i32)) return error.Overflow;
    return @intCast(n);
}

/// Parse a command offset and an optional signed adjustment.
pub const Nice = struct {
    increment: i32 = 10,
    command: usize = 1,

    /// The caller handles help and a bare query separately.
    pub fn parse(args: []const [:0]const u8) !Nice {
        if (args.len < 2) return error.Usage;
        var plan = Nice{};
        const arg = args[1];
        const prefix = "--adjustment=";
        if (mem.eql(u8, arg, "-n") or mem.eql(u8, arg, "--adjustment")) {
            if (args.len < 4) return error.Usage;
            plan.increment = try value(args[2]);
            plan.command = 3;
        } else if (mem.startsWith(u8, arg, prefix)) {
            plan.increment = try value(arg[prefix.len..]);
            plan.command = 2;
        } else if (mem.startsWith(u8, arg, "-") and !mem.eql(u8, arg, "--")) {
            plan.increment = try value(arg[1..]);
            plan.command = 2;
        }
        if (plan.command < args.len and mem.eql(u8, args[plan.command], "--")) plan.command += 1;
        if (plan.command >= args.len) return error.Usage;
        return plan;
    }
};

test "signed priority parser covers both boundaries and rejects malformed targets" {
    const t = std.testing;
    try t.expectEqual(std.math.minInt(i32), try value("-2147483648"));
    try t.expectEqual(std.math.maxInt(i32), try value("+2147483647"));
    try t.expectEqual(0, try id("0"));
    try t.expectError(error.Overflow, value("2147483648"));
    try t.expectError(error.Overflow, value("-2147483649"));
    try t.expectError(error.Overflow, id("2147483648"));
    for ([_][]const u8{ "", "+", "-", "0xff", "--9", "1_0", " 2" }) |s|
        try t.expectError(error.InvalidNumber, value(s));
}

test "nice defaults and command boundaries are unambiguous" {
    const t = std.testing;
    try t.expectEqual(Nice{}, try Nice.parse(&.{ "nice", "echo" }));
    try t.expectEqual(Nice{ .command = 4, .increment = -4 }, try Nice.parse(&.{ "nice", "-n", "-4", "--", "echo" }));
    try t.expectEqual(Nice{ .command = 2, .increment = 2 }, try Nice.parse(&.{ "nice", "--adjustment=+2", "ps" }));
    try t.expectError(error.Usage, Nice.parse(&.{ "nice", "--" }));
    try t.expectError(error.Usage, Nice.parse(&.{ "nice", "-n", "4" }));
}
