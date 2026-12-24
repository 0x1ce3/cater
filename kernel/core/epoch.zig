//! Layer 1 conversion between uptime and Unix time. The BSP selects the
//! origin before starting other CPUs. Pure conversions reject invalid RTC
//! samples and saturate large deadlines without wrapping into the past.

const std = @import("std");

/// Available bootstrap sources in descending precision.
pub const Source = enum { rtc, firmware, uptime };

/// Unix time in microseconds corresponding to monotonic time zero.
pub const Origin = struct {
    unix_us: u64 = 0,
    source: Source = .uptime,

    /// Prefer a hardware sample paired with the nearest monotonic reading.
    /// Firmware supplies whole seconds. An absent clock leaves uptime intact.
    pub fn select(rtc_ns: ?u64, elapsed_us: u64, firmware_s: ?i64) Origin {
        if (rtc_ns) |ns| {
            const us = ns / std.time.ns_per_us;
            if (ns != std.math.maxInt(u64) and us > elapsed_us)
                return .{ .unix_us = us - elapsed_us, .source = .rtc };
        }
        if (firmware_s) |seconds| {
            if (seconds > 0 and seconds <= std.math.maxInt(u64) / std.time.ns_per_s)
                return .{ .unix_us = @as(u64, @intCast(seconds)) * std.time.us_per_s, .source = .firmware };
        }
        return .{};
    }

    /// Convert a monotonic timestamp captured now or at packet arrival.
    pub fn wall(self: Origin, elapsed_us: u64) u64 {
        return self.unix_us +| elapsed_us;
    }

    /// Convert an absolute real-time wait to a monotonic deadline.
    pub fn deadline(self: Origin, unix_us: u64) u64 {
        return unix_us -| self.unix_us;
    }
};

test "the RTC overrides the lower resolution firmware date without counting boot twice" {
    const t = std.testing;
    const when = Origin.select(1_700_000_003_123_456_789, 3_000_025, 1_700_000_001);
    try t.expectEqual(Source.rtc, when.source);
    try t.expectEqual(1_700_000_000_123_431, when.unix_us);
    try t.expectEqual(1_700_000_003_123_456, when.wall(3_000_025));
    try t.expectEqual(3_000_025, when.deadline(when.wall(3_000_025)));
    try t.expectEqual(0, when.deadline(1000));
    try t.expectEqual(std.math.maxInt(u64), when.wall(std.math.maxInt(u64)));
}

test "implausible RTC or firmware readings fall back without a negative epoch" {
    const t = std.testing;
    for ([_]?u64{ null, 0, 99, std.math.maxInt(u64) }) |ns| {
        const date = Origin.select(ns, 10, 1_600_000_000);
        try t.expectEqual(Source.firmware, date.source);
        try t.expectEqual(1_600_000_000_000_000, date.unix_us);
    }
    for ([_]?i64{ null, -1, 0, std.math.maxInt(i64) }) |sec| {
        const date = Origin.select(null, 0, sec);
        try t.expectEqual(Source.uptime, date.source);
        try t.expectEqual(35, date.wall(35));
        try t.expectEqual(35, date.deadline(35));
    }
}
