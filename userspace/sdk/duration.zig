//! Userspace duration parser. Conversion is exact and has no shared state.

const std = @import("std");
const mem = std.mem;

/// Parse an elapsed duration into nanoseconds without rounding down.
pub fn parse(arg: []const u8) !u64 {
    var value = arg;
    var scale: u64 = std.time.ns_per_s;
    for ([_][]const u8{ "ms", "s", "m", "h" }, [_]u64{ std.time.ns_per_ms, std.time.ns_per_s, std.time.ns_per_min, std.time.ns_per_hour }) |unit, ns| {
        if (!mem.endsWith(u8, value, unit)) continue;
        value = value[0 .. value.len - unit.len];
        scale = ns;
        break;
    }
    return @import("decimal.zig").scaled(value, scale);
}

test "deadline units and fractions are exact without floating point" {
    const t = std.testing;
    try t.expectEqual(0, try parse("0"));
    try t.expectEqual(1, try parse("0.000000001s"));
    try t.expectEqual(10_500_000, try parse("10.5ms"));
    try t.expectEqual(500_000_000, try parse(".5"));
    try t.expectEqual(75_000_000_000, try parse("1.25m"));
    try t.expectEqual(5_400_000_000_000, try parse("1.5h"));
    try t.expectEqual(std.math.maxInt(u64), try parse("18446744073.709551615"));
    try t.expectError(error.Overflow, parse("18446744073.709551616"));
    try t.expectError(error.Overflow, parse("18446744074s"));
}
