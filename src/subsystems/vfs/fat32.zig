//! Layer 3 FAT32 operations for the flat data volume created by mkimage.
//! The caller serializes all access. Mount validates both FATs and all live
//! chains before any writes. An I/O failure disables the cached volume.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const Sector = block.Sector;
const Error = @import("vnode.zig").VfsError;

const sector_size = @sizeOf(Sector);
const Entry = [32]u8;
const root_sectors = 8;
const per_sector = sector_size / @sizeOf(Entry);
const first_file_cluster = 2 + root_sectors;
const max_fat_sectors = 1024;
const eoc = 0x0fff_ffff;
const min_eoc = 0x0fff_fff8;

/// Number of short directory entries in the preallocated root.
pub const slots = root_sectors * per_sector;

fn shortName(name: []const u8) Error![11]u8 {
    const dot = mem.indexOfScalar(u8, name, '.') orelse name.len;
    const ext = if (dot == name.len) "" else name[dot + 1 ..];
    if (dot == 0 or (dot != name.len and ext.len == 0)) return error.InvalidPath;
    if (dot > 8 or ext.len > 3) return error.NameTooLong;
    var result: [11]u8 = @splat(' ');
    for (name, 0..) |ch, i| {
        if (i == dot) continue;
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidPath;
        result[if (i < dot) i else 8 + i - dot - 1] = std.ascii.toUpper(ch);
    }
    return result;
}

fn displayName(entry: *const Entry, out: *[12]u8) []const u8 {
    const stem = mem.trimEnd(u8, entry[0..8], " ");
    const ext = mem.trimEnd(u8, entry[8..11], " ");
    for (stem, 0..) |c, i| out[i] = std.ascii.toLower(c);
    if (ext.len == 0) return out[0..stem.len];
    out[stem.len] = '.';
    for (ext, 0..) |c, i| out[stem.len + 1 + i] = std.ascii.toLower(c);
    return out[0 .. stem.len + 1 + ext.len];
}

fn firstCluster(entry: *const Entry) u32 {
    return @as(u32, mem.readInt(u16, entry[20..22], .little)) << 16 |
        mem.readInt(u16, entry[26..28], .little);
}

fn setFirst(entry: *Entry, cluster: u32) void {
    mem.writeInt(u16, entry[20..22], @truncate(cluster >> 16), .little);
    mem.writeInt(u16, entry[26..28], @truncate(cluster), .little);
}

fn clusters(bytes: u64) u32 {
    return @intCast((bytes + sector_size - 1) / sector_size);
}

/// In-memory metadata for one exclusively owned, write-through volume.
pub const Volume = struct {
    allocator: mem.Allocator,
    disk: block.Device,
    fat_start: u32,
    data_start: u32,
    limit: u32,
    fat: []Sector,
    root: [slots]Entry = undefined,
    dirty: std.bit_set.Static(max_fat_sectors) = .empty,
    hint: u32 = first_file_cluster,
    free: u32 = 0,
    failed: bool = false,

    /// Loads the supported FAT32 geometry and rejects unrelated or corrupt disks.
    pub fn mount(allocator: mem.Allocator, disk: block.Device) Error!*Volume {
        var boot: Sector = undefined;
        try disk.read(0, &boot);
        const reserved = mem.readInt(u16, boot[14..16], .little);
        const total = mem.readInt(u32, boot[32..36], .little);
        const fat_size = mem.readInt(u32, boot[36..40], .little);
        if (!mem.eql(u8, boot[71..82], "CATER DATA ") or !mem.eql(u8, boot[82..90], "FAT32   ") or
            !mem.eql(u8, boot[510..], "\x55\xaa") or mem.readInt(u16, boot[11..13], .little) != sector_size or
            boot[13] != 1 or reserved != 32 or boot[16] != 2 or mem.readInt(u32, boot[17..21], .little) != 0 or
            mem.readInt(u16, boot[22..24], .little) != 0 or mem.readInt(u32, boot[28..32], .little) != 0 or
            mem.readInt(u32, boot[40..44], .little) != 0 or mem.readInt(u32, boot[44..48], .little) != 2 or
            total != disk.sectors or fat_size == 0 or fat_size > max_fat_sectors) return error.NotSupported;
        const data_start = reserved + 2 * fat_size;
        if (total < data_start + 65_525 or total - data_start + 2 > fat_size * 128) return error.IoError;

        const self = try allocator.create(Volume);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .disk = disk,
            .fat_start = reserved,
            .data_start = data_start,
            .limit = total - data_start + 2,
            .fat = try allocator.alloc(Sector, fat_size),
        };
        errdefer allocator.free(self.fat);
        for (self.fat, 0..) |*sector, i| {
            var other: Sector = undefined;
            try disk.read(reserved + i, sector);
            try disk.read(reserved + fat_size + i, &other);
            if (!mem.eql(u8, sector, &other)) return error.IoError;
        }
        if (self.next(0) != min_eoc or self.next(1) < min_eoc) return error.IoError;
        for (0..root_sectors) |i| {
            const next_cluster = self.next(@intCast(2 + i));
            if (if (i + 1 == root_sectors) next_cluster < min_eoc else next_cluster != 3 + i) return error.IoError;
            try disk.read(data_start + i, self.rootSector(i));
        }
        try self.validateFiles();
        return self;
    }

    /// Releases cached metadata once the last vnode is gone.
    pub fn deinit(self: *Volume) void {
        const allocator = self.allocator;
        allocator.free(self.fat);
        allocator.destroy(self);
    }

    fn rootSector(self: *Volume, i: usize) *Sector {
        return @ptrCast(self.root[i * per_sector ..][0..per_sector]);
    }

    fn validateFiles(self: *Volume) Error!void {
        const seen = try self.allocator.alloc(bool, self.limit);
        defer self.allocator.free(seen);
        @memset(seen, false);
        var ended = false;
        for (&self.root, 0..) |*entry, index| {
            if (entry[0] == 0) ended = true;
            if (!self.occupied(index)) continue;
            if (ended or entry[11] != 0x20) return error.NotSupported;
            var buf: [12]u8 = undefined;
            const canonical = shortName(displayName(entry, &buf)) catch return error.IoError;
            if (!mem.eql(u8, &canonical, entry[0..11]) or self.find(canonical) != index) return error.IoError;
            var c = firstCluster(entry);
            const n = clusters(self.size(index));
            if (n == 0 and c != 0) return error.IoError;
            for (0..n) |_| {
                if (c < first_file_cluster or c >= self.limit or seen[c]) return error.IoError;
                seen[c] = true;
                c = self.next(c);
            }
            if (n != 0 and c < min_eoc) return error.IoError;
        }
        // Unreferenced allocated clusters (e.g. after power loss) stay reserved.
        for (first_file_cluster..self.limit) |i| {
            if (self.next(@intCast(i)) == 0) self.free += 1;
        }
    }

    fn occupied(self: *Volume, index: usize) bool {
        const first = self.root[index][0];
        return first != 0 and first != 0xe5;
    }

    fn find(self: *Volume, key: [11]u8) ?usize {
        for (&self.root, 0..) |*entry, i| {
            if (mem.eql(u8, entry[0..11], &key)) return i;
        }
        return null;
    }

    /// Returns the canonical short name for a live directory slot.
    pub fn nameAt(self: *Volume, index: usize, buf: *[12]u8) ?[]const u8 {
        if (!self.occupied(index)) return null;
        return displayName(&self.root[index], buf);
    }

    /// Resolves an ASCII 8.3 filename case-insensitively.
    pub fn lookup(self: *Volume, name: []const u8) Error!usize {
        if (self.failed) return error.IoError;
        return self.find(try shortName(name)) orelse error.NotFound;
    }

    /// Reads the cached byte count for a live file.
    pub fn size(self: *Volume, index: usize) u32 {
        return mem.readInt(u32, self.root[index][28..32], .little);
    }

    fn next(self: *Volume, c: u32) u32 {
        const off = (c % 128) * 4;
        return mem.readInt(u32, self.fat[c / 128][off..][0..4], .little) & eoc;
    }

    fn link(self: *Volume, c: u32, value: u32) void {
        const off = (c % 128) * 4;
        const cell = self.fat[c / 128][off..][0..4];
        const high = mem.readInt(u32, cell, .little) & ~@as(u32, eoc);
        mem.writeInt(u32, cell, high | value, .little);
        self.dirty.set(c / 128);
    }

    fn flushFat(self: *Volume) Error!void {
        var it = self.dirty.iterator(.{});
        while (it.next()) |i| {
            try self.disk.write(self.fat_start + i, &self.fat[i]);
            try self.disk.write(self.fat_start + self.fat.len + i, &self.fat[i]);
        }
        try self.disk.flush();
        self.dirty = .empty;
    }

    fn flushEntry(self: *Volume, index: usize) Error!void {
        const sector = index / per_sector;
        try self.disk.write(self.data_start + sector, self.rootSector(sector));
        try self.disk.flush();
    }

    /// Creates an empty file in a free short entry.
    pub fn create(self: *Volume, name: []const u8) Error!usize {
        if (self.failed) return error.IoError;
        const key = try shortName(name);
        if (self.find(key) != null) return error.AlreadyExists;
        for (&self.root, 0..) |*entry, i| {
            if (self.occupied(i)) continue;
            errdefer self.failed = true;
            @memset(entry, 0);
            @memcpy(entry[0..11], &key);
            entry[11] = 0x20;
            try self.flushEntry(i);
            return i;
        }
        return error.NoSpace;
    }

    /// Persists truncation or deletion before making the old chain reusable.
    pub fn clear(self: *Volume, index: usize, remove: bool) Error!void {
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        const entry = &self.root[index];
        var c = firstCluster(entry);
        setFirst(entry, 0);
        mem.writeInt(u32, entry[28..32], 0, .little);
        if (remove) entry[0] = 0xe5;
        try self.flushEntry(index);
        if (c == 0) return;
        while (c < min_eoc) {
            const next_c = self.next(c);
            self.link(c, 0);
            self.free += 1;
            self.hint = @min(self.hint, c);
            c = next_c;
        }
        try self.flushFat();
    }

    fn extend(self: *Volume, entry: *Entry, count: u32) void {
        var tail = firstCluster(entry);
        if (tail != 0) {
            while (self.next(tail) < min_eoc) tail = self.next(tail);
        }
        // Free space was checked before changing any metadata.
        for (0..count) |_| {
            while (self.next(self.hint) != 0) self.hint += 1;
            const c = self.hint;
            self.free -= 1;
            self.link(c, eoc);
            if (tail == 0) setFirst(entry, c) else self.link(tail, c);
            tail = c;
        }
    }

    fn clusterAt(self: *Volume, index: usize, offset: u64) u32 {
        var c = firstCluster(&self.root[index]);
        for (0..offset / sector_size) |_| c = self.next(c);
        return c;
    }

    /// Reads through a validated cluster chain, stopping at EOF.
    pub fn read(self: *Volume, index: usize, offset: u64, dst: []u8) Error!usize {
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        const n = @min(dst.len, self.size(index) -| offset);
        if (n == 0) return 0;
        var c = self.clusterAt(index, offset);
        var done: usize = 0;
        while (done < n) {
            var sector: Sector = undefined;
            try self.disk.read(self.data_start + c - 2, &sector);
            const start = (offset + done) % sector_size;
            const chunk = @min(n - done, sector_size - start);
            @memcpy(dst[done..][0..chunk], sector[start..][0..chunk]);
            done += chunk;
            c = self.next(c);
        }
        return done;
    }

    /// Zero-fills holes and persists both FATs and payload before publishing EOF.
    pub fn write(self: *Volume, index: usize, offset: u64, src: []const u8) Error!usize {
        if (self.failed) return error.IoError;
        if (src.len == 0) return 0;
        const end = std.math.add(u64, offset, src.len) catch return error.NoSpace;
        if (end > std.math.maxInt(u32)) return error.NoSpace;
        const old_size = self.size(index);
        const extra = clusters(end) -| clusters(old_size);
        if (extra > self.free) return error.NoSpace;
        errdefer self.failed = true;
        if (extra > 0) self.extend(&self.root[index], extra);
        var pos = @min(offset, old_size);
        var c = self.clusterAt(index, pos);
        while (pos < end) {
            const base = pos - pos % sector_size;
            const stop = @min(end, base + sector_size);
            const lba = self.data_start + c - 2;
            var sector: Sector = @splat(0);
            if (base < old_size and (pos > base or stop < @min(base + sector_size, old_size))) try self.disk.read(lba, &sector);
            const payload = @min(stop, @max(pos, offset));
            @memset(sector[pos - base .. payload - base], 0);
            if (payload < stop) @memcpy(sector[payload - base .. stop - base], src[payload - offset .. stop - offset]);
            try self.disk.write(lba, &sector);
            c = self.next(c);
            pos = stop;
        }
        try self.flushFat();
        if (end > old_size) {
            mem.writeInt(u32, self.root[index][28..32], @intCast(end), .little);
            try self.flushEntry(index);
        }
        return src.len;
    }
};
