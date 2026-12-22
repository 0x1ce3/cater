//! Layer 3 FAT32 operations for the data volume created by mkimage.
//! The caller serializes access. Mount recovers an interrupted transaction
//! before validating both FATs and live chains. I/O failures freeze the cache.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const Sector = block.Sector;
const vnode = @import("vnode.zig");
const journal = @import("fat_journal.zig");
const names = @import("vfat.zig");
const fields = @import("timestamps.zig");
const dates = @import("fat_time.zig");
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
    target: @import("notify_state.zig").Target = .{},
    parent: *Directory,
    index: usize,
    long_slots: usize,
    name: []const u8,
    subdir: ?*Directory = null,
    ino: u64,
    times: fields.Times = .{},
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
    parent: ?*Directory = null,
    owner: ?*Record = null,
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

/// Shared geometry contract for mounting and read-only host inspection.
pub const Geometry = struct {
    reserved: u32,
    total: u32,
    fat_size: u32,
    data_start: u32,
    fs_info: u16,
    backup: u16,

    /// Reject incompatible layouts before computing any FAT or data address.
    pub fn read(disk: block.Device) Error!Geometry {
        var boot: Sector = undefined;
        try disk.read(0, &boot);
        return parse(&boot, disk.sectors);
    }

    /// Decode a boot record against the actual device size.
    pub fn parse(boot: *const Sector, sectors: u64) Error!Geometry {
        const reserved = mem.readInt(u16, boot[14..16], .little);
        const total = mem.readInt(u32, boot[32..36], .little);
        const fat_size = mem.readInt(u32, boot[36..40], .little);
        if (!mem.eql(u8, boot[71..82], "CATER DATA ") or !mem.eql(u8, boot[82..90], "FAT32   ") or
            !mem.eql(u8, boot[510..], "\x55\xaa") or mem.readInt(u16, boot[11..13], .little) != sector_size or
            boot[13] != 1 or reserved != 32 or boot[16] != 2 or mem.readInt(u32, boot[17..21], .little) != 0 or
            mem.readInt(u16, boot[22..24], .little) != 0 or mem.readInt(u32, boot[28..32], .little) != 0 or
            mem.readInt(u32, boot[40..44], .little) != 0 or mem.readInt(u32, boot[44..48], .little) != 2 or
            total != sectors or fat_size == 0 or fat_size > max_fat_sectors) return error.NotSupported;
        const data_start = reserved + 2 * fat_size;
        if (total < data_start + 65_525 or total - data_start + 2 > fat_size * 128) return error.IoError;

        const fs_info = mem.readInt(u16, boot[48..50], .little);
        const backup = mem.readInt(u16, boot[50..52], .little);
        if ((fs_info != 0 and fs_info != 1) or (backup != 0 and backup != 6)) return error.NotSupported;
        return .{
            .reserved = reserved,
            .total = total,
            .fat_size = fat_size,
            .data_start = data_start,
            .fs_info = fs_info,
            .backup = backup,
        };
    }
};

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
    dirty: journal.Dirty = .empty,
    log: journal.Journal = .{},
    recovery: journal.Recovery = .clean,
    hint: u32 = 2,
    free: u32 = 0,
    failed: bool = false,
    clock: ?*const fn () fields.Stamp = null,
    root_times: fields.Times = .{},

    /// Loads the supported FAT32 geometry and rejects unrelated or corrupt disks.
    pub fn mount(allocator: mem.Allocator, disk: block.Device) Error!*Volume {
        const geometry = try Geometry.read(disk);
        const fat_size = geometry.fat_size;
        const reserved = geometry.reserved;
        const data_start = geometry.data_start;
        const total = geometry.total;
        const recovery = try journal.recover(disk, fat_size);
        const self = try allocator.create(Volume);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .disk = disk,
            .recovery = recovery,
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
            record.times = dates.load(entry);
            dir.records.appendAssumeCapacity(record);
            decoder = .{};

            var c = firstCluster(entry);
            if (entry[11] == attr_dir) {
                if (record.size() != 0) return error.IoError;
                record.subdir = try self.addDirectory(c, if (dir == self.root) 0 else dir.first);
                record.subdir.?.parent = dir;
                record.subdir.?.owner = record;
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

    /// Flush all completed updates to stable storage, including the device cache.
    pub fn sync(self: *Volume) Error!void {
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        try self.disk.flush();
    }

    fn commit(self: *Volume) Error!void {
        try self.log.commit(self.disk, self.fat, &self.dirty);
    }

    fn writePage(self: *Volume, page: *Page) Error!void {
        try self.log.stage(self.disk, self.data_start + page.cluster - 2, page.bytes());
    }

    fn stageRecord(self: *Volume, record: *Record) Error!void {
        const first = (record.index - record.long_slots) / per_sector;
        const last = record.index / per_sector;
        for (record.parent.pages.items[first .. last + 1]) |page| try self.writePage(page);
    }

    /// The mounted filesystem supplies its clock. Raw disk inspection and
    /// deterministic recovery fixtures never depend on the host's date.
    pub fn useClock(self: *Volume, clock: *const fn () fields.Stamp) void {
        self.clock = clock;
        self.root_times.change = clock();
    }

    fn stageShort(self: *Volume, record: *Record) Error!void {
        try self.writePage(record.parent.pages.items[record.index / per_sector]);
    }

    // Stage the date and data together. An overwrite within a two-second
    // interval needs no extra directory sector in the journal.
    fn modified(self: *Volume, record: *Record, sample: ?fields.Stamp, resized: bool) Error!void {
        var dirty = resized;
        if (sample) |now| {
            record.times.change = now;
            const stamp = dates.modify(now);
            if (record.times.modify.sec != stamp.sec) {
                record.times.modify = stamp;
                dates.store(record.entry(), record.times, .{ .modify = true });
                dirty = true;
            }
        }
        if (dirty) try self.stageShort(record);
    }

    fn membership(self: *Volume, dir: *Directory, now: fields.Stamp) Error!void {
        if (dir.owner) |owner| {
            try self.modified(owner, now, false);
        } else {
            // The FAT32 root has no parent short entry.
            self.root_times.change = now;
            self.root_times.modify = dates.modify(now);
        }
    }

    /// Charge only successful client reads. Internal comparisons and dirty
    /// writeback never advance access time or commit an unrelated transaction.
    pub fn accessed(self: *Volume, record: ?*Record) Error!void {
        if (self.failed) return error.IoError;
        const clock = self.clock orelse return;
        const times = if (record) |r| &r.times else &self.root_times;
        var updated = times.*;
        updated.read(clock());
        const day = dates.access(updated.access);
        if (day.sec == times.access.sec) return;
        times.access = day;
        if (record) |r| {
            errdefer self.failed = true;
            dates.store(r.entry(), times.*, .{ .access = true });
            try self.stageShort(r);
            try self.commit();
        }
    }

    /// Resolve both fields inside the caller's volume lock and journal
    /// the short entry once. Change time is live only on a FAT filesystem.
    pub fn setTimes(self: *Volume, record: ?*Record, update: fields.Update) Error!void {
        if (self.failed) return error.IoError;
        if (update.omitted()) return;
        const clock = self.clock orelse return error.NotSupported;
        const times = if (record) |r| &r.times else &self.root_times;
        const old = times.*;
        times.apply(update, clock());
        if (update.access != .keep) times.access = dates.access(times.access);
        if (update.modify != .keep) times.modify = dates.modify(times.modify);
        const a = old.access.sec != times.access.sec;
        const m = old.modify.sec != times.modify.sec;
        if (!a and !m) return;
        if (record) |r| {
            errdefer self.failed = true;
            dates.store(r.entry(), times.*, .{ .access = a, .modify = m });
            try self.stageShort(r);
            try self.commit();
        }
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
            child.parent = dir;
            child.owner = record;
            _ = try child.addPage(self.allocator, 0);
        }
        const extra = if (grow) try dir.addPage(self.allocator, 0) else null;

        errdefer self.failed = true;
        const created = if (self.clock) |clock| clock() else null;
        if (created) |when| record.times = dates.create(when);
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
            if (created != null) {
                for (0..2) |i| dates.store(child.slot(i), record.times, .{ .birth = true, .access = true, .modify = true });
            }
            try self.writePage(page);
        }
        for (start..index) |i| encoded.write(dir.slot(i), index - i, key);
        fillEntry(dir.slot(index), key, if (is_dir) attr_dir else attr_file, if (record.subdir) |child| child.first else 0);
        if (created) |when| {
            dates.store(record.entry(), record.times, .{ .birth = true, .access = true, .modify = true });
            try self.membership(dir, when);
        }
        try self.stageRecord(record);
        try self.commit();
        dir.records.appendAssumeCapacity(record);
        return record;
    }

    fn releaseChain(self: *Volume, first: u32) void {
        if (first == 0) return;
        var c = first;
        while (c < min_eoc) {
            const next_c = self.next(c);
            self.link(c, 0);
            self.free += 1;
            self.hint = @min(self.hint, c);
            c = next_c;
        }
    }

    /// Resize in one journal transaction. Extending with a one-byte write
    /// uses the normal zero-hole path, including any partial old sector.
    pub fn resize(self: *Volume, record: *Record, size: u64) Error!void {
        if (self.failed) return error.IoError;
        if (record.subdir != null) return error.IsADirectory;
        const old = record.size();
        if (size == old) return;
        if (size > old) {
            _ = try self.write(record, size - 1, &.{0});
            return;
        }

        errdefer self.failed = true;
        const entry = record.entry();
        if (size == 0) {
            self.releaseChain(firstCluster(entry));
            setFirst(entry, 0);
        } else if (clusters(size) < clusters(old)) {
            const tail = self.clusterAt(record, size - 1);
            const suffix = self.next(tail);
            self.link(tail, eoc);
            self.releaseChain(suffix);
        }
        // Bytes past EOF in the retained sector are never exposed. Growth
        // zeros them before publishing a larger size in the directory.
        mem.writeInt(u32, entry[28..32], @intCast(size), .little);
        try self.modified(record, if (self.clock) |clock| clock() else null, true);
        try self.commit();
    }

    /// Drop all clusters while preserving the directory entry.
    pub fn truncate(self: *Volume, record: *Record) Error!void {
        try self.resize(record, 0);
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
        try self.retireSlots(record);
        self.releaseChain(first);
        if (self.clock) |clock| try self.membership(dir, clock());
        try self.commit();
        if (record.subdir) |child| self.dropDirectory(child);
        detach(record);
        record.destroy(self.allocator);
    }

    fn retireSlots(self: *Volume, record: *Record) Error!void {
        for (record.index - record.long_slots..record.index + 1) |i| record.parent.slot(i)[0] = 0xe5;
        try self.stageRecord(record);
    }

    fn detach(record: *Record) void {
        const records = &record.parent.records;
        _ = records.orderedRemove(mem.indexOfScalar(*Record, records.items, record).?);
    }

    /// Move the stable source record. Aliases, vnodes and any shared mapping
    /// still refer to that record. Replacement follows the unlink busy rule.
    pub fn rename(self: *Volume, from: *Directory, old: []const u8, to: *Directory, name: []const u8, exclusive: bool) Error!void {
        const src = try self.lookup(from, old);
        const encoded = try names.Encoded.init(name);
        const target = to.find(name);
        if (target != null and exclusive) return error.AlreadyExists;
        if (target == src and mem.eql(u8, src.name, name)) return;
        const victim = if (target == src) null else target;
        if (src.subdir) |child| {
            var ancestor: ?*Directory = to;
            while (ancestor) |dir| : (ancestor = dir.parent) {
                if (dir == child) return error.InvalidPath;
            }
        }
        if (victim) |other| {
            if (other.subdir) |dir| {
                if (src.subdir == null) return error.IsADirectory;
                if (dir.records.items.len != 0) return error.NotEmpty;
            } else if (src.subdir != null) return error.NotADirectory;
            if (other.handles.load(.acquire) != 0) return error.Busy;
        }

        const key = try to.makeKey(name);
        // Prefer an existing slot run even on a completely full volume.
        const index = if (victim != null and victim.?.long_slots >= encoded.count)
            victim.?.index
        else if (from == to and src.long_slots >= encoded.count)
            src.index
        else
            to.vacantRun(encoded.count + 1) + encoded.count;
        const grow = index >= to.pages.items.len * per_sector;
        if (grow and self.free == 0) return error.NoSpace;
        if (from != to and victim == null) try to.records.ensureUnusedCapacity(self.allocator, 1);
        const new_name = try self.allocator.dupe(u8, name);
        var transferred = false;
        errdefer if (!transferred) self.allocator.free(new_name);
        const extra = if (grow) try to.addPage(self.allocator, 0) else null;
        errdefer self.failed = true;
        if (extra) |page| {
            page.cluster = self.takeCluster();
            @memset(page.bytes(), 0);
            self.link(to.pages.items[to.pages.items.len - 2].cluster, page.cluster);
        }
        const saved = src.entry().*;
        try self.retireSlots(src);
        if (victim) |other| {
            self.releaseChain(firstCluster(other.entry()));
            try self.retireSlots(other);
        }
        if (src.subdir) |child| {
            if (from != to) {
                child.parent = to;
                child.parent_cluster = if (to == self.root) 0 else to.first;
                setFirst(child.slot(1), child.parent_cluster);
                try self.writePage(child.pages.items[0]);
            }
        }
        for (index - encoded.count..index) |i| encoded.write(to.slot(i), index - i, key);
        to.slot(index).* = saved;
        @memcpy(to.slot(index)[0..11], &key);
        if (victim) |other| {
            if (other.subdir) |child| self.dropDirectory(child);
            detach(other);
            other.destroy(self.allocator);
        }
        detach(src);
        self.allocator.free(src.name);
        src.name = new_name;
        transferred = true;
        src.parent = to;
        src.index = index;
        src.long_slots = encoded.count;
        to.records.appendAssumeCapacity(src);
        if (self.clock) |clock| {
            const now = clock();
            src.times.change = now;
            try self.membership(from, now);
            if (from != to) try self.membership(to, now);
        }
        try self.stageRecord(src);
        try self.commit();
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
            const sector = &self.log.scratch;
            try self.disk.read(self.data_start + c - 2, sector);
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
        if (src.len > 4096) {
            var written: usize = 0;
            while (written < src.len) {
                const n = @min(4096, src.len - written);
                written += try self.write(record, offset + written, src[written..][0..n]);
            }
            return written;
        }
        errdefer self.failed = true;
        if (extra > 0) self.extend(record.entry(), extra);
        var pos = @min(offset, old_size);
        var c = self.clusterAt(record, pos);
        while (pos < end) {
            const base = pos - pos % sector_size;
            const stop = @min(end, base + sector_size);
            const lba = self.data_start + c - 2;
            const sector = &self.log.scratch;
            @memset(sector, 0);
            if (base < old_size and (pos > base or stop < @min(base + sector_size, old_size))) try self.disk.read(lba, sector);
            const payload = @min(stop, @max(pos, offset));
            @memset(sector[pos - base .. payload - base], 0);
            if (payload < stop) @memcpy(sector[payload - base .. stop - base], src[payload - offset .. stop - offset]);
            if (base < old_size) {
                try self.log.stage(self.disk, lba, sector);
            } else try self.disk.write(lba, sector);
            c = self.next(c);
            pos = stop;
        }
        if (end > old_size) {
            mem.writeInt(u32, record.entry()[28..32], @intCast(end), .little);
        }
        try self.modified(record, if (self.clock) |clock| clock() else null, end > old_size);
        try self.commit();
        return src.len;
    }
};
