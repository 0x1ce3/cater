//! Layer 3 FAT32 operations for the data volume created by mkimage.
//! The caller serializes all access. Mount validates both FATs and all live
//! chains before any writes. An I/O failure disables the cached volume.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const Sector = block.Sector;
const vnode = @import("vnode.zig");
const names = @import("vfat.zig");
const Error = vnode.VfsError;
const Entry = names.Entry;
const sector_size = @sizeOf(Sector);
const per_sector = sector_size / @sizeOf(Entry);
const max_fat_sectors = 1024;
const eoc = 0x0fff_ffff;
const min_eoc = 0x0fff_fff8;
const attr_dir = 0x10;
const attr_file = 0x20;

const Page = struct {
    cluster: u32,
    entries: [per_sector]Entry = undefined,

    fn bytes(self: *Page) *Sector {
        return @ptrCast(&self.entries);
    }
};

/// Stable file identity shared by every vnode opened through a name or alias.
pub const Record = struct {
    parent: *Directory,
    index: usize,
    long_slots: usize,
    name: []const u8,
    subdir: ?*Directory = null,
    ino: u64,
    handles: std.atomic.Value(u32) = .init(0),

    fn entry(self: *const Record) *Entry {
        return self.parent.slot(self.index);
    }

    /// Returns the length from the authoritative short entry under the volume lock.
    pub fn size(self: *const Record) u32 {
        return mem.readInt(u32, self.entry()[28..32], .little);
    }

    fn destroy(self: *Record, allocator: mem.Allocator) void {
        allocator.free(self.name);
        allocator.destroy(self);
    }
};

/// Directory pages follow the FAT chain. Only live short entries own records.
pub const Directory = struct {
    node: std.DoublyLinkedList.Node = .{},
    first: u32,
    parent_cluster: u32,
    pages: std.ArrayList(*Page) = .empty,
    records: std.ArrayList(*Record) = .empty,

    fn slot(self: *Directory, index: usize) *Entry {
        return &self.pages.items[index / per_sector].entries[index % per_sector];
    }

    fn find(self: *Directory, name: []const u8) ?*Record {
        const key = names.keyFor(name);
        for (self.records.items) |record| {
            if (std.ascii.eqlIgnoreCase(name, record.name)) return record;
            if (key) |short| {
                if (mem.eql(u8, &short, record.entry()[0..11])) return record;
            }
        }
        return null;
    }

    fn makeKey(self: *Directory, name: []const u8) Error!names.Key {
        if (names.keyFor(name)) |key| return key;
        var number: u32 = 1;
        while (true) : (number += 1) {
            const key = try names.alias(name, number);
            var buf: [12]u8 = undefined;
            if (self.find(names.shortDisplay(key, &buf)) == null) return key;
        }
    }

    fn vacantRun(self: *Directory, needed: usize) usize {
        var start: usize = 0;
        for (0..self.pages.items.len * per_sector) |i| {
            const marker = self.slot(i)[0];
            if (marker == 0) break;
            if (marker != 0xe5) start = i + 1;
            if (i + 1 - start >= needed) break;
        }
        return start;
    }

    fn addPage(self: *Directory, allocator: mem.Allocator, cluster: u32) Error!*Page {
        const page = try allocator.create(Page);
        errdefer allocator.destroy(page);
        page.cluster = cluster;
        try self.pages.append(allocator, page);
        return page;
    }

    fn prepareRecord(self: *Directory, allocator: mem.Allocator, name: []const u8, index: usize, long_slots: usize) Error!*Record {
        try self.records.ensureUnusedCapacity(allocator, 1);
        const record = try allocator.create(Record);
        errdefer allocator.destroy(record);
        record.* = .{
            .parent = self,
            .index = index,
            .long_slots = long_slots,
            .name = try allocator.dupe(u8, name),
            .ino = vnode.allocIno(),
        };
        return record;
    }
};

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
    root: *Directory = undefined,
    directories: std.DoublyLinkedList = .{},
    dirty: std.bit_set.Static(max_fat_sectors) = .empty,
    hint: u32 = 2,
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
        errdefer self.destroyDirectories();
        self.root = try self.addDirectory(2, 0);
        const seen = try allocator.alloc(bool, self.limit);
        defer allocator.free(seen);
        @memset(seen, false);
        // Subdirectories append to this same list. A corrupt, deeply nested
        // tree cannot recurse on the small kernel stack.
        var current = self.directories.first;
        while (current) |node| : (current = node.next) {
            const dir: *Directory = @fieldParentPtr("node", node);
            try self.loadDirectory(dir, seen);
        }
        // Orphaned allocations after a failed update stay reserved.
        for (2..self.limit) |i| {
            if (self.next(@intCast(i)) == 0) self.free += 1;
        }
        return self;
    }

    /// Releases cached metadata once the last vnode is gone.
    pub fn deinit(self: *Volume) void {
        const allocator = self.allocator;
        self.destroyDirectories();
        allocator.free(self.fat);
        allocator.destroy(self);
    }

    fn addDirectory(self: *Volume, first: u32, parent: u32) Error!*Directory {
        const dir = try self.allocator.create(Directory);
        dir.* = .{ .first = first, .parent_cluster = parent };
        self.directories.append(&dir.node);
        return dir;
    }

    fn dropDirectory(self: *Volume, dir: *Directory) void {
        self.directories.remove(&dir.node);
        for (dir.pages.items) |page| self.allocator.destroy(page);
        dir.pages.deinit(self.allocator);
        for (dir.records.items) |record| record.destroy(self.allocator);
        dir.records.deinit(self.allocator);
        self.allocator.destroy(dir);
    }

    fn destroyDirectories(self: *Volume) void {
        while (self.directories.first) |node| {
            self.dropDirectory(@fieldParentPtr("node", node));
        }
    }

    fn claim(self: *Volume, seen: []bool, cluster: u32) Error!u32 {
        if (cluster < 2 or cluster >= self.limit or seen[cluster]) return error.IoError;
        seen[cluster] = true;
        return self.next(cluster);
    }

    fn checkDot(entry: *Entry, key: *const names.Key, target: u32) Error!void {
        if (!mem.eql(u8, entry[0..11], key) or entry[11] != attr_dir or firstCluster(entry) != target or
            mem.readInt(u32, entry[28..32], .little) != 0) return error.IoError;
    }

    fn loadDirectory(self: *Volume, dir: *Directory, seen: []bool) Error!void {
        var cluster = dir.first;
        while (true) {
            const next_cluster = try self.claim(seen, cluster);
            const page = try dir.addPage(self.allocator, cluster);
            try self.disk.read(self.data_start + cluster - 2, page.bytes());
            if (next_cluster >= min_eoc) break;
            cluster = next_cluster;
        }
        if (dir != self.root) {
            try checkDot(dir.slot(0), ".          ", dir.first);
            try checkDot(dir.slot(1), "..         ", dir.parent_cluster);
        }

        var decoder = names.Decoder{};
        var ended = false;
        const start: usize = if (dir == self.root) 0 else 2;
        for (start..dir.pages.items.len * per_sector) |i| {
            const entry = dir.slot(i);
            if (entry[0] == 0 or entry[0] == 0xe5) {
                if (decoder.count != 0) return error.IoError;
                if (entry[0] == 0) ended = true;
                continue;
            }
            if (ended) return error.IoError;
            if (entry[11] == names.attr_long) {
                try decoder.push(entry);
                continue;
            }
            if (entry[11] != attr_file and entry[11] != attr_dir) return error.NotSupported;
            var buf: [names.max_bytes]u8 = undefined;
            const name = try decoder.finish(entry[0..11].*, &buf);
            var alias_buf: [12]u8 = undefined;
            if (dir.find(name) != null or dir.find(names.shortDisplay(entry[0..11].*, &alias_buf)) != null)
                return error.IoError;
            const record = try dir.prepareRecord(self.allocator, name, i, decoder.count);
            dir.records.appendAssumeCapacity(record);
            decoder = .{};

            var c = firstCluster(entry);
            if (entry[11] == attr_dir) {
                if (record.size() != 0) return error.IoError;
                record.subdir = try self.addDirectory(c, if (dir == self.root) 0 else dir.first);
            } else {
                const n = clusters(record.size());
                for (0..n) |_| c = try self.claim(seen, c);
                if (if (n == 0) c != 0 else c < min_eoc) return error.IoError;
            }
        }
        if (decoder.count != 0) return error.IoError;
    }

    /// Looks up one name or alias without traversing any path separators.
    pub fn lookup(self: *Volume, dir: *Directory, name: []const u8) Error!*Record {
        if (self.failed) return error.IoError;
        try names.validate(name);
        return dir.find(name) orelse error.NotFound;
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

    fn writePage(self: *Volume, page: *Page) Error!void {
        try self.disk.write(self.data_start + page.cluster - 2, page.bytes());
    }

    fn flushEntry(self: *Volume, record: *Record) Error!void {
        try self.writePage(record.parent.pages.items[record.index / per_sector]);
        try self.disk.flush();
    }

    fn takeCluster(self: *Volume) u32 {
        // Allocation callers have already reserved enough space for the operation.
        while (self.next(self.hint) != 0) self.hint += 1;
        const cluster = self.hint;
        self.link(cluster, eoc);
        self.free -= 1;
        return cluster;
    }

    fn fillEntry(entry: *Entry, key: names.Key, attr: u8, first: u32) void {
        @memset(entry, 0);
        @memcpy(entry[0..11], &key);
        entry[11] = attr;
        setFirst(entry, first);
    }

    /// Creates a file or directory, extending the parent chain if necessary.
    pub fn create(self: *Volume, dir: *Directory, name: []const u8, is_dir: bool) Error!*Record {
        if (self.failed) return error.IoError;
        const encoded = try names.Encoded.init(name);
        if (dir.find(name) != null) return error.AlreadyExists;
        const key = try dir.makeKey(name);
        const start = dir.vacantRun(encoded.count + 1);
        const index = start + encoded.count;
        const grow = index >= dir.pages.items.len * per_sector;
        comptime std.debug.assert(names.max_bytes <= 13 * (per_sector - 1));
        if (@as(u32, @intFromBool(grow)) + @as(u32, @intFromBool(is_dir)) > self.free) return error.NoSpace;

        // Complete all fallible memory allocation before changing either FAT.
        const record = try dir.prepareRecord(self.allocator, name, index, encoded.count);
        errdefer record.destroy(self.allocator);
        errdefer if (record.subdir) |child| self.dropDirectory(child);
        if (is_dir) {
            const child = try self.addDirectory(0, if (dir == self.root) 0 else dir.first);
            record.subdir = child;
            _ = try child.addPage(self.allocator, 0);
        }
        const extra = if (grow) try dir.addPage(self.allocator, 0) else null;

        errdefer self.failed = true;
        if (extra) |page| {
            const tail = dir.pages.items[dir.pages.items.len - 2];
            page.cluster = self.takeCluster();
            @memset(page.bytes(), 0);
            try self.writePage(page);
            self.link(tail.cluster, page.cluster);
        }
        if (record.subdir) |child| {
            child.first = self.takeCluster();
            const page = child.pages.items[0];
            page.cluster = child.first;
            @memset(page.bytes(), 0);
            fillEntry(child.slot(0), ".          ".*, attr_dir, child.first);
            fillEntry(child.slot(1), "..         ".*, attr_dir, child.parent_cluster);
            try self.writePage(page);
        }
        if (grow or is_dir) {
            // Newly reachable directory clusters must already contain valid data.
            try self.disk.flush();
            try self.flushFat();
        }

        for (start..index) |i| encoded.write(dir.slot(i), index - i, key);
        fillEntry(dir.slot(index), key, if (is_dir) attr_dir else attr_file, if (record.subdir) |child| child.first else 0);
        if (start / per_sector != index / per_sector) {
            try self.writePage(dir.pages.items[start / per_sector]);
            try self.disk.flush();
        }
        try self.flushEntry(record);
        dir.records.appendAssumeCapacity(record);
        return record;
    }

    fn releaseChain(self: *Volume, first: u32) Error!void {
        if (first == 0) return;
        var c = first;
        while (c < min_eoc) {
            const next_c = self.next(c);
            self.link(c, 0);
            self.free += 1;
            self.hint = @min(self.hint, c);
            c = next_c;
        }
        try self.flushFat();
    }

    /// Truncates a regular file to zero before freeing its old chain.
    pub fn truncate(self: *Volume, record: *Record) Error!void {
        if (self.failed) return error.IoError;
        if (record.subdir != null) return error.IsADirectory;
        errdefer self.failed = true;
        const entry = record.entry();
        const first = firstCluster(entry);
        setFirst(entry, 0);
        mem.writeInt(u32, entry[28..32], 0, .little);
        try self.flushEntry(record);
        try self.releaseChain(first);
    }

    /// Removes only closed files or empty directories. Retire the short entry
    /// before reusing its clusters or any slot in its long-name sequence.
    pub fn unlink(self: *Volume, dir: *Directory, name: []const u8, is_dir: bool) Error!void {
        const record = try self.lookup(dir, name);
        if (record.subdir) |child| {
            if (!is_dir) return error.IsADirectory;
            if (child.records.items.len != 0) return error.NotEmpty;
        } else if (is_dir) return error.NotADirectory;
        if (record.handles.load(.acquire) != 0) return error.Busy;

        errdefer self.failed = true;
        const first = firstCluster(record.entry());
        const start = record.index - record.long_slots;
        for (start..record.index + 1) |i| dir.slot(i)[0] = 0xe5;
        try self.flushEntry(record);
        if (start / per_sector != record.index / per_sector) {
            try self.writePage(dir.pages.items[start / per_sector]);
            try self.disk.flush();
        }
        try self.releaseChain(first);
        if (record.subdir) |child| self.dropDirectory(child);
        _ = dir.records.orderedRemove(mem.indexOfScalar(*Record, dir.records.items, record).?);
        record.destroy(self.allocator);
    }

    fn extend(self: *Volume, entry: *Entry, count: u32) void {
        var tail = firstCluster(entry);
        if (tail != 0) {
            while (self.next(tail) < min_eoc) tail = self.next(tail);
        }
        // Free space was checked before changing any metadata.
        for (0..count) |_| {
            const c = self.takeCluster();
            if (tail == 0) setFirst(entry, c) else self.link(tail, c);
            tail = c;
        }
    }

    fn clusterAt(self: *Volume, record: *Record, offset: u64) u32 {
        var c = firstCluster(record.entry());
        for (0..offset / sector_size) |_| c = self.next(c);
        return c;
    }

    /// Reads through a validated cluster chain, stopping at EOF.
    pub fn read(self: *Volume, record: *Record, offset: u64, dst: []u8) Error!usize {
        if (self.failed) return error.IoError;
        if (record.subdir != null) return error.IsADirectory;
        errdefer self.failed = true;
        const n = @min(dst.len, record.size() -| offset);
        if (n == 0) return 0;
        var c = self.clusterAt(record, offset);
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
    pub fn write(self: *Volume, record: *Record, offset: u64, src: []const u8) Error!usize {
        if (self.failed) return error.IoError;
        if (record.subdir != null) return error.IsADirectory;
        if (src.len == 0) return 0;
        const end = std.math.add(u64, offset, src.len) catch return error.NoSpace;
        if (end > std.math.maxInt(u32)) return error.NoSpace;
        const old_size = record.size();
        const extra = clusters(end) -| clusters(old_size);
        if (extra > self.free) return error.NoSpace;
        errdefer self.failed = true;
        if (extra > 0) self.extend(record.entry(), extra);
        var pos = @min(offset, old_size);
        var c = self.clusterAt(record, pos);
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
            mem.writeInt(u32, record.entry()[28..32], @intCast(end), .little);
            try self.flushEntry(record);
        }
        return src.len;
    }
};
