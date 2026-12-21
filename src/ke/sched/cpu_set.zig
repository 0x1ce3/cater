//! Layer 1 logical CPU masks. The scheduler supplies a nonempty set of
//! online CPUs. Selection is pure and can also be tested on the host.

const std = @import("std");

/// One logical CPU in the 64-bit scheduler and userspace mask.
pub fn bit(id: u32) u64 {
    std.debug.assert(id < 64);
    return @as(u64, 1) << @intCast(id);
}

/// Intersect with the online set and reject a request with no usable CPU.
pub fn restrict(requested: u64, online: u64) error{InvalidArgument}!u64 {
    const set = requested & online;
    if (set == 0) return error.InvalidArgument;
    return set;
}

/// Round-robin by position among the allowed CPUs, including sparse sets.
pub fn select(set: u64, ordinal: u32) u32 {
    std.debug.assert(set != 0);
    var rest = set;
    var skip = ordinal % @popCount(set);
    while (skip != 0) : (skip -= 1) rest &= rest - 1;
    return @ctz(rest);
}

test "only online CPUs participate in permitted masks" {
    const high = bit(63);
    try std.testing.expectEqual(high | 4, try restrict(high | 6, high | 5));
    try std.testing.expectError(error.InvalidArgument, restrict(0, 1));
    try std.testing.expectError(error.InvalidArgument, restrict(high, 15));
    try std.testing.expectError(error.InvalidArgument, restrict(5, 0));
}

test "round robin placement uses set bits rather than CPU count" {
    const t = std.testing;
    for ([_]u32{ 0, 2, 63, 0, 2, 63 }, 0..) |expected, i|
        try t.expectEqual(expected, select(bit(63) | 5, @intCast(i)));
    try t.expectEqual(55, select(bit(55), std.math.maxInt(u32)));
    try t.expectEqual(63, select(std.math.maxInt(u64), std.math.maxInt(u32)));
}
