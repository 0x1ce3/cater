//! Userspace numeric arguments. Reject partial input, silent rounding and
//! overflow before a caller opens a file or creates a child process.

const std = @import("std");
const mem = std.mem;

/// Accept nonempty ASCII decimal digits without signs or separators.
pub fn decimal(bytes: []const u8) !u64 {
    if (bytes.len == 0) return error.InvalidNumber;
    var value: u64 = 0;
    for (bytes) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidNumber;
        value = try std.math.add(u64, try std.math.mul(u64, value, 10), c - '0');
    }
    return value;
}

/// Convert whole or fractional units to an exact number of ticks.
pub fn scaled(value: []const u8, scale: u64) !u64 {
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
