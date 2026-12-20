//! Layer 3 VFAT directory name codec. Each scan owns its decoder. Validate
//! ordinal order, checksum and bounded UTF-16 before exposing a UTF-8 name.

const std = @import("std");
const mem = std.mem;
const vnode = @import("vnode.zig");
const Error = vnode.VfsError;

/// The VFS returns each component in one DirEntry.
pub const max_bytes = @sizeOf(@FieldType(vnode.DirEntry, "name_buf"));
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
    return std.ascii.isAlphanumeric(ch) or mem.indexOfScalar(u8, "$%'-_@~\x60!(){}^#&", ch) != null;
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

/// Short entries on earlier Cater volumes display in lowercase.
pub fn shortDisplay(key: Key, buf: *[12]u8) []const u8 {
    const stem = mem.trimEnd(u8, key[0..8], " ");
    const ext = mem.trimEnd(u8, key[8..], " ");
    for (stem, 0..) |ch, i| buf[i] = std.ascii.toLower(ch);
    if (ext.len == 0) return buf[0..stem.len];
    buf[stem.len] = '.';
    for (ext, 0..) |ch, i| buf[stem.len + 1 + i] = std.ascii.toLower(ch);
    return buf[0 .. stem.len + 1 + ext.len];
}

fn aliasPart(out: []u8, part: []const u8) usize {
    var n: usize = 0;
    for (part) |ch| {
        if (n == out.len) break;
        if (ch == ' ' or ch == '.') continue;
        out[n] = if (shortChar(ch)) std.ascii.toUpper(ch) else '_';
        n += 1;
    }
    return n;
}

/// Generates a candidate alias. The directory must check for collisions.
pub fn alias(name: []const u8, number: u32) Error!Key {
    var suffix_buf: [8]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "~{d}", .{number}) catch return error.NoSpace;
    const dot = mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
    var key: Key = @splat(' ');
    const stem = if (dot == 0) name[1..] else name[0..dot];
    var n = aliasPart(key[0 .. 8 - suffix.len], stem);
    if (n == 0 and suffix.len < 8) {
        key[0] = '_';
        n = 1;
    }
    @memcpy(key[n..][0..suffix.len], suffix);
    if (dot != 0 and dot < name.len) _ = aliasPart(key[8..], name[dot + 1 ..]);
    return key;
}

fn checksum(key: Key) u8 {
    var sum: u8 = 0;
    for (key) |ch| sum = ((sum >> 1) | (sum << 7)) +% ch;
    return sum;
}

/// UTF-16 storage for the slots preceding a short entry.
pub const Encoded = struct {
    units: Units = @splat(0xffff),
    count: usize = 0,

    /// Retains mixed case and non-8.3 characters using a long name.
    pub fn init(name: []const u8) Error!Encoded {
        try validate(name);
        var result = Encoded{};
        var buf: [12]u8 = undefined;
        if (keyFor(name)) |key| {
            if (mem.eql(u8, shortDisplay(key, &buf), name)) return result;
        }
        const len = std.unicode.utf8ToUtf16Le(&result.units, name) catch return error.InvalidPath;
        result.count = (len + offsets.len - 1) / offsets.len;
        // A full final slot has no terminator.
        if (len % offsets.len != 0) result.units[len] = 0;
        return result;
    }

    /// Writes slot ordinal 1 nearest the alias, highest ordinal first on disk.
    pub fn write(self: *const Encoded, entry: *Entry, ordinal: usize, key: Key) void {
        @memset(entry, 0);
        entry[0] = @intCast(ordinal);
        if (ordinal == self.count) entry[0] |= 0x40;
        entry[11] = attr_long;
        entry[13] = checksum(key);
        const start = (ordinal - 1) * offsets.len;
        for (offsets, 0..) |offset, i| {
            @memcpy(entry[offset..][0..2], mem.asBytes(&self.units[start + i]));
        }
    }
};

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
