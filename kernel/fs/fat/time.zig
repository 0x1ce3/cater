//! Layer 3 FAT short-entry calendar fields. All conversions are UTC.
//! The volume lock protects entry bytes. This codec performs no I/O and
//! leaves the name, attributes, cluster number and file length intact.

const std = @import("std");
const Date = @import("cater_abi").calendar.Date;
const fields = @import("../vfs/timestamps.zig");
const Stamp = fields.Stamp;
const Times = fields.Times;
const Entry = @import("vfat.zig").Entry;

const first = (Date{ .year = 1980, .month = 1, .day = 1 }).toUnix().?;
const last = (Date{ .year = 2107, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 59 }).toUnix().?;

fn clamp(stamp: Stamp) Stamp {
    if (stamp.sec < first) return .{ .sec = first };
    if (stamp.sec > last) return .{ .sec = last, .nsec = 999_999_999 };
    return stamp;
}

/// FAT stores only the UTC day for access.
pub fn access(stamp: Stamp) Stamp {
    const t = clamp(stamp);
    return .{ .sec = @divFloor(t.sec, 86400) * 86400 };
}

/// Last-write times have two-second resolution.
pub fn modify(stamp: Stamp) Stamp {
    return .{ .sec = clamp(stamp).sec & ~@as(i64, 1) };
}

/// Birth includes a hundredths field that also holds the odd second.
pub fn create(now: Stamp) Times {
    const b = clamp(now);
    return .{
        .access = access(b),
        .modify = modify(b),
        .change = now,
        .birth = .{ .sec = b.sec, .nsec = b.nsec / 10_000_000 * 10_000_000 },
    };
}

fn decode(date: u16, time: u16, hundredths: u8) ?Stamp {
    if (date == 0 or hundredths >= 200) return null;
    const calendar = Date{
        .year = 1980 + (date >> 9),
        .month = @intCast((date >> 5) & 15),
        .day = @intCast(date & 31),
        .hour = @intCast(time >> 11),
        .minute = @intCast((time >> 5) & 63),
        .second = @intCast((time & 31) * 2 + hundredths / 100),
    };
    return .{
        .sec = calendar.toUnix() orelse return null,
        .nsec = @as(u32, hundredths % 100) * 10_000_000,
    };
}

fn word(entry: *const Entry, comptime offset: usize) u16 {
    return std.mem.readInt(u16, entry[offset..][0..2], .little);
}

/// Imported volumes can have empty date fields. A missing creation date
/// stays absent, and the last write supplies change time after a remount.
pub fn load(entry: *const Entry) Times {
    const m = decode(word(entry, 24), word(entry, 22), 0) orelse Stamp{};
    return .{
        .birth = decode(word(entry, 16), word(entry, 14), entry[13]),
        .access = decode(word(entry, 18), 0, 0) orelse .{},
        .modify = m,
        .change = m,
    };
}

fn put(entry: *Entry, comptime offset: usize, value: u16) void {
    std.mem.writeInt(u16, entry[offset..][0..2], value, .little);
}

fn encode(entry: *Entry, comptime offset: usize, stamp: Stamp) void {
    if (stamp.sec < first or stamp.sec > last) return;
    const d = Date.fromUnix(stamp.sec).?;
    const date = ((d.year - 1980) << 9) | (@as(u16, d.month) << 5) | d.day;
    put(entry, offset, date);
    if (offset != 18) {
        const time = (@as(u16, d.hour) << 11) | (@as(u16, d.minute) << 5) | (d.second / 2);
        put(entry, offset - 2, time);
    }
    if (offset == 16) entry[13] = @intCast(@as(u32, d.second % 2) * 100 + stamp.nsec / 10_000_000);
}

/// Store only selected fields. An omitted or unknown field keeps
/// its original bytes, even when another field is updated in the same entry.
pub fn store(entry: *Entry, value: Times, mask: struct { birth: bool = false, access: bool = false, modify: bool = false }) void {
    if (mask.birth) encode(entry, 16, value.birth.?);
    if (mask.access) encode(entry, 18, value.access);
    if (mask.modify) encode(entry, 24, value.modify);
}

test "short entry calendar round trips, odd seconds, fractions and clamp limits" {
    const t = std.testing;
    for ([_]Stamp{
        .{ .sec = std.math.minInt(i64) },
        .{ .sec = first },
        .{ .sec = 951_782_401, .nsec = 349_000_000 },
        .{ .sec = 2_147_483_648 },
        .{ .sec = last, .nsec = 999_999_999 },
        .{ .sec = std.math.maxInt(i64) },
    }) |stamp| {
        var entry: Entry = @splat(0xcd);
        const times = create(stamp);
        store(&entry, times, .{ .birth = true, .access = true, .modify = true });
        const value = load(&entry);
        try t.expectEqual(times.birth.?, value.birth.?);
        try t.expectEqual(times.access, value.access);
        try t.expectEqual(times.modify, value.modify);
        try t.expectEqual(value.change, value.modify);
        for (entry, 0..) |byte, i| {
            if (i < 13 or i == 20 or i == 21 or i >= 26) try t.expectEqual(0xcd, byte);
        }
        if (stamp.sec == 951_782_401) {
            try t.expectEqual(134, entry[13]);
            try t.expectEqual(0x285d, word(&entry, 16));
            try t.expectEqual(951_782_400, value.modify.sec);
        }
    }
}

test "absent and invalid calendar fields are never normalized into other dates" {
    const t = std.testing;
    var entry: Entry = @splat(0);
    try t.expectEqual(Times{}, load(&entry));
    put(&entry, 16, 0x285d);
    entry[13] = 200;
    put(&entry, 18, 0x285e);
    put(&entry, 24, 0x285d);
    put(&entry, 22, 31);
    try t.expectEqual(Times{}, load(&entry));
    store(&entry, create(.{ .sec = last }), .{ .modify = true });
    try t.expectEqual(last - 1, load(&entry).modify.sec);
    try t.expectEqual(0x285e, word(&entry, 18));
    try t.expectEqual(200, entry[13]);
}
