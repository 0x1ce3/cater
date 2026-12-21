//! Layer 0 proleptic Gregorian calendar for the shared ABI and SDK.
//! Conversions use bounded integer arithmetic, UTC and no shared state.

const std = @import("std");

const common = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };

fn beforeYear(year: u32) u32 {
    const y = year - 1;
    return 365 * y + y / 4 - y / 100 + y / 400;
}

fn monthLength(year: u16, month: u8) u8 {
    if (month == 2 and year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) return 29;
    return common[month - 1];
}

/// One-based calendar fields, with a 24-hour time and no leap seconds.
pub const Date = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,

    /// Split signed Unix time, including the final second before 1970.
    pub fn fromUnix(seconds: i64) ?Date {
        const days = @divFloor(seconds, 86400) + beforeYear(1970);
        if (days < 0 or days >= beforeYear(10000)) return null;
        var lo: u16 = 1;
        var hi: u16 = 10000;
        while (hi - lo > 1) {
            const middle = (hi + lo) / 2;
            if (beforeYear(middle) <= days) lo = middle else hi = middle;
        }
        var index: u16 = @intCast(days - beforeYear(lo));
        var month: u8 = 1;
        while (index >= monthLength(lo, month)) : (month += 1)
            index -= monthLength(lo, month);
        const daytime: u32 = @intCast(@mod(seconds, 86400));
        return .{
            .year = lo,
            .month = month,
            .day = @intCast(index + 1),
            .hour = @intCast(daytime / 3600),
            .minute = @intCast(daytime / 60 % 60),
            .second = @intCast(daytime % 60),
        };
    }

    /// Return the one-based day of year, rejecting invalid calendar fields.
    pub fn ordinal(self: Date) ?u16 {
        if (self.year == 0 or self.year > 9999 or self.month == 0 or self.month > 12) return null;
        if (self.day == 0 or self.day > monthLength(self.year, self.month)) return null;
        var total: u16 = self.day;
        var month: u8 = 1;
        while (month < self.month) : (month += 1) total += monthLength(self.year, month);
        return total;
    }

    /// Return Sunday as zero, through Saturday as six.
    pub fn weekday(self: Date) ?u8 {
        const day = self.ordinal() orelse return null;
        return @intCast((beforeYear(self.year) + day) % 7);
    }

    /// Reject invalid times instead of carrying surplus days into a new month.
    pub fn toUnix(self: Date) ?i64 {
        const day = self.ordinal() orelse return null;
        if (self.hour > 23 or self.minute > 59 or self.second > 59) return null;
        const days = @as(i64, beforeYear(self.year)) + day - 1 - beforeYear(1970);
        return days * 86400 + @as(i64, self.hour) * 3600 + @as(i64, self.minute) * 60 + self.second;
    }
};

test "Gregorian boundaries, weekdays and invalid dates" {
    const t = std.testing;
    const epoch = Date.fromUnix(0).?;
    try t.expectEqual(Date{ .year = 1970, .month = 1, .day = 1 }, epoch);
    try t.expectEqual(4, epoch.weekday().?);
    try t.expectEqual(Date{ .year = 1969, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 }, Date.fromUnix(-1).?);
    const leap = Date{ .year = 2000, .month = 2, .day = 29 };
    try t.expectEqual(951_782_400, leap.toUnix().?);
    try t.expectEqual(60, leap.ordinal().?);
    try t.expectEqual(2, leap.weekday().?);
    for ([_]Date{
        .{ .year = 0, .month = 1, .day = 1 },
        .{ .year = 1900, .month = 2, .day = 29 },
        .{ .year = 2100, .month = 2, .day = 29 },
        .{ .year = 2000, .month = 13, .day = 1 },
        .{ .year = 2000, .month = 6, .day = 31 },
        .{ .year = 2024, .month = 2, .day = 29, .second = 60 },
    }) |bad| try t.expectEqual(null, bad.toUnix());
    for ([_]i64{ std.math.minInt(i64), -62_135_596_801, 253_402_300_800, std.math.maxInt(i64) }) |s|
        try t.expectEqual(null, Date.fromUnix(s));
    for ([_]i64{ -62_135_596_800, -1, 0, 2_147_483_648, 253_402_300_799 }) |s|
        try t.expectEqual(s, Date.fromUnix(s).?.toUnix().?);
}

test "every day of a Gregorian 400-year cycle round trips at midnight" {
    const t = std.testing;
    for (0..146097) |i| {
        const seconds: i64 = @intCast(i * 86400);
        const date = Date.fromUnix(seconds).?;
        try t.expectEqual(seconds, date.toUnix().?);
        try t.expectEqual((i + 4) % 7, date.weekday().?);
    }
}
