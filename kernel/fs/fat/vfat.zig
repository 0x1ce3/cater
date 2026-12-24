//! Layer 3 FAT name policy and read-only audit. State is private to each
//! directory scan. FatFs owns name encoding and alias allocation.

const std = @import("std");
const mem = std.mem;
const records = @import("../records.zig");
const Error = records.VfsError;

/// The VFS returns each component in one DirEntry.
pub const max_bytes = @sizeOf(@FieldType(records.DirEntry, "name_buf"));
/// One on-disk directory slot, either an alias or part of a long name.
pub const Entry = [32]u8;
/// Padded uppercase base and extension used to identify a short entry.
pub const Key = [11]u8;
/// Attribute identifying long-name slots.
pub const attr_long = 0x0f;

const offsets = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
const max_slots = (max_bytes + offsets.len - 1) / offsets.len;
const Units = [max_slots * offsets.len]u16;

/// Checks UTF-8, component length and reserved FAT characters.
pub fn validate(name: []const u8) Error!void {
    if (name.len > max_bytes) return error.NameTooLong;
    if (name.len == 0 or name[name.len - 1] == '.' or name[name.len - 1] == ' ') return error.InvalidPath;
    for (name) |ch| {
        if (ch < 0x20 or mem.indexOfScalar(u8, "\"*/:<>?\\|", ch) != null) return error.InvalidPath;
    }
    if (!std.unicode.utf8ValidateSlice(name) or mem.indexOf(u8, name, "\xef\xbf\xbf") != null) return error.InvalidPath;
}

fn shortChar(ch: u8) bool {
    // Non-ASCII short-name bytes use the FatFs OEM code page.
    return ch >= 0x80 or std.ascii.isAlphanumeric(ch) or mem.indexOfScalar(u8, "$%'-_@~\x60!(){}^#&", ch) != null;
}

/// Converts a representable 8.3 component to its case-insensitive lookup key.
pub fn keyFor(name: []const u8) ?Key {
    const dot = mem.indexOfScalar(u8, name, '.') orelse name.len;
    if (dot == 0 or dot > 8 or dot + 1 == name.len or name.len > dot + 4) return null;
    var key: Key = @splat(' ');
    for (name, 0..) |ch, i| {
        if (i == dot) continue;
        if (!shortChar(ch)) return null;
        key[if (i < dot) i else 8 + i - dot - 1] = std.ascii.toUpper(ch);
    }
    return key;
}

/// Fold a short entry to ASCII lowercase for the independent audit.
pub fn shortDisplay(key: Key, buf: *[12]u8) []const u8 {
    const stem = mem.trimEnd(u8, key[0..8], " ");
    const ext = mem.trimEnd(u8, key[8..], " ");
    for (stem, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
    if (ext.len == 0) return buf[0..stem.len];
    buf[stem.len] = '.';
    for (ext, 0..) |ch, i| buf[stem.len + 1 + i] = std.ascii.toLower(ch);
    return buf[0 .. stem.len + 1 + ext.len];
}

fn checksum(key: Key) u8 {
    var sum: u8 = 0;
    for (key) |ch| sum = ((sum >> 1) | (sum << 7)) +% ch;
    return sum;
}

/// State across adjacent VFAT slots, including sector and cluster boundaries.
pub const Decoder = struct {
    units: Units = undefined,
    count: usize = 0,
    remaining: usize = 0,
    sum: u8 = 0,

    /// Rejects missing, repeated, malformed or out-of-order long-name slots.
    pub fn push(self: *Decoder, entry: *const Entry) Error!void {
        if (entry[11] != attr_long or entry[12] != 0 or entry[26] != 0 or entry[27] != 0) return error.IoError;
        const ordinal = entry[0] & ~@as(u8, 0x40);
        if (ordinal == 0 or ordinal > max_slots) return error.IoError;
        if (entry[0] & 0x40 != 0) {
            if (self.count != 0) return error.IoError;
            self.count = ordinal;
            self.remaining = ordinal;
            self.sum = entry[13];
        }
        if (ordinal != self.remaining or self.sum != entry[13]) return error.IoError;
        self.remaining -= 1;
        const start = self.remaining * offsets.len;
        for (offsets, 0..) |offset, i| {
            @memcpy(mem.asBytes(&self.units[start + i]), entry[offset..][0..2]);
        }
    }

    /// Decodes the name belonging to this alias. Reset after consuming it.
    pub fn finish(self: *const Decoder, key: Key, buf: *[max_bytes]u8) Error![]const u8 {
        var short: [12]u8 = undefined;
        const display = shortDisplay(key, &short);
        const canonical = keyFor(display) orelse return error.IoError;
        if (!mem.eql(u8, &canonical, &key)) return error.IoError;
        if (self.count == 0) {
            @memcpy(buf[0..display.len], display);
            return buf[0..display.len];
        }
        if (self.remaining != 0 or checksum(key) != self.sum) return error.IoError;
        const units = self.units[0 .. self.count * offsets.len];
        const len = mem.indexOfScalar(u16, units, 0) orelse units.len;
        if (len <= units.len - offsets.len or len > max_bytes) return error.IoError;
        if (len < units.len and !mem.allEqual(u16, units[len + 1 ..], 0xffff)) return error.IoError;
        // The conversion API assumes space for three bytes per UTF-16 unit.
        var utf8: [max_bytes * 3]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&utf8, units[0..len]) catch return error.IoError;
        validate(utf8[0..n]) catch return error.IoError;
        @memcpy(buf[0..n], utf8[0..n]);
        return buf[0..n];
    }
};
