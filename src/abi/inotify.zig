//! Layer 0 Linux file notification ABI. Records are native-endian and
//! use a padded name field. Decoding borrows the caller's byte slice.

const std = @import("std");

/// A successful read.
pub const IN_ACCESS: u32 = 0x0000_0001;
/// Data changed through a write or truncation.
pub const IN_MODIFY: u32 = 0x0000_0002;
/// Metadata or link count changed.
pub const IN_ATTRIB: u32 = 0x0000_0004;
/// Last reference to a writable description closed.
pub const IN_CLOSE_WRITE: u32 = 0x0000_0008;
/// Last reference to a read-only description closed.
pub const IN_CLOSE_NOWRITE: u32 = 0x0000_0010;
/// An open description was created.
pub const IN_OPEN: u32 = 0x0000_0020;
/// Old parent and name, paired by cookie.
pub const IN_MOVED_FROM: u32 = 0x0000_0040;
/// New parent and name, paired by cookie.
pub const IN_MOVED_TO: u32 = 0x0000_0080;
/// A child appeared.
pub const IN_CREATE: u32 = 0x0000_0100;
/// A child was removed.
pub const IN_DELETE: u32 = 0x0000_0200;
/// The watched inode was deleted.
pub const IN_DELETE_SELF: u32 = 0x0000_0400;
/// The watched inode moved.
pub const IN_MOVE_SELF: u32 = 0x0000_0800;
/// Linux unmount report bit.
pub const IN_UNMOUNT: u32 = 0x0000_2000;
/// Events were lost on this instance.
pub const IN_Q_OVERFLOW: u32 = 0x0000_4000;
/// This watch has been removed.
pub const IN_IGNORED: u32 = 0x0000_8000;
/// Require a directory.
pub const IN_ONLYDIR: u32 = 0x0100_0000;
/// Resolve the final component without following a link.
pub const IN_DONT_FOLLOW: u32 = 0x0200_0000;
/// Suppress further events for unlinked children.
pub const IN_EXCL_UNLINK: u32 = 0x0400_0000;
/// Fail if this inode is already watched.
pub const IN_MASK_CREATE: u32 = 0x1000_0000;
/// Extend the current mask.
pub const IN_MASK_ADD: u32 = 0x2000_0000;
/// The subject is a directory.
pub const IN_ISDIR: u32 = 0x4000_0000;
/// Remove the watch after its first matching event.
pub const IN_ONESHOT: u32 = 0x8000_0000;
/// Both close events.
pub const IN_CLOSE = IN_CLOSE_WRITE | IN_CLOSE_NOWRITE;
/// Both parent-directory move events.
pub const IN_MOVE = IN_MOVED_FROM | IN_MOVED_TO;
/// All events a watch may request.
pub const IN_ALL_EVENTS: u32 = 0x0fff;

/// Fixed header, followed by len bytes including any terminating NULs.
pub const Header = extern struct {
    wd: i32,
    mask: u32,
    cookie: u32 = 0,
    len: u32 = 0,
};

/// Return the number of bytes occupied by a padded component.
pub fn nameSize(n: usize) usize {
    return if (n == 0) 0 else std.mem.alignForward(usize, n + 1, @sizeOf(Header));
}

/// Decoded header and an optional borrowed child name.
pub const Event = struct {
    header: Header,
    name: []const u8,
};

/// Parse a complete event without assuming that the input is aligned.
/// On error the caller keeps the original slice.
pub fn next(bytes: *[]const u8) error{BadRecord}!?Event {
    const n = @sizeOf(Header);
    if (bytes.len == 0) return null;
    if (bytes.len < n) return error.BadRecord;
    const h = std.mem.bytesToValue(Header, bytes.*[0..n]);
    if (h.len > bytes.len - n or h.len % n != 0) return error.BadRecord;
    const raw = bytes.*[n..][0..h.len];
    const end = if (h.len == 0) 0 else std.mem.indexOfScalar(u8, raw, 0) orelse return error.BadRecord;
    if (!std.mem.allEqual(u8, raw[end..], 0)) return error.BadRecord;
    bytes.* = bytes.*[n + h.len ..];
    return .{ .header = h, .name = raw[0..end] };
}

test "Linux file events decode at odd addresses and keep the next record" {
    const t = std.testing;
    try t.expectEqual(16, @sizeOf(Header));
    try t.expectEqual(12, @offsetOf(Header, "len"));
    try t.expectEqual(0, nameSize(0));
    try t.expectEqual(16, nameSize(15));
    try t.expectEqual(32, nameSize(16));
    var buffer: [49]u8 = @splat(0);
    const a = Header{ .wd = 7, .mask = IN_MOVED_TO | IN_ISDIR, .cookie = 23, .len = 16 };
    const b = Header{ .wd = -1, .mask = IN_Q_OVERFLOW };
    @memcpy(buffer[1..17], std.mem.asBytes(&a));
    @memcpy(buffer[17..21], "data");
    @memcpy(buffer[33..], std.mem.asBytes(&b));
    var s: []const u8 = buffer[1..];
    const first = (try next(&s)).?;
    try t.expectEqualDeep(a, first.header);
    try t.expectEqualStrings("data", first.name);
    try t.expectEqualDeep(b, (try next(&s)).?.header);
    try t.expect(try next(&s) == null);
}

test "truncation and missing terminators cannot advance a notification reader" {
    const t = std.testing;
    var buf: [32]u8 = @splat('x');
    const h = Header{ .wd = 1, .mask = IN_OPEN, .len = 16 };
    @memcpy(buf[0..16], std.mem.asBytes(&h));
    for (1..33) |size| {
        var bytes: []const u8 = buf[0..size];
        try t.expectError(error.BadRecord, next(&bytes));
        try t.expectEqual(size, bytes.len);
    }
    buf[16] = 0;
    var all: []const u8 = &buf;
    try t.expectError(error.BadRecord, next(&all));
}
