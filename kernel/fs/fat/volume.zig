//! Layer 3 FAT namespace and file identity. The mount mutex protects
//! records, FatFs and sector transactions. Caller-visible record changes
//! follow durable commit. Open records cannot be unlinked or replaced.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const driver = @import("fatfs.zig");
const Storage = @import("storage.zig");
const audit = @import("audit.zig");
const names = @import("vfat.zig");
const dates = @import("time.zig");
const fields = @import("../vfs/timestamps.zig");
const fs_records = @import("../records.zig");
const Error = fs_records.VfsError;
const mem = std.mem;
const Allocator = mem.Allocator;

/// All aliases resolve to this stable object, including across renames.
pub const Record = struct {
    target: @import("../events/notify_state.zig").Target = .{},
    parent: *Directory,
    index: u32 = 0,
    name: []const u8,
    alias: [37]u8 = @splat(0),
    subdir: ?*Directory = null,
    ino: u64,
    length: u64 = 0,
    readonly: bool = false,
    long_name: bool = false,
    times: fields.Times = .{},
    handles: std.atomic.Value(u32) = .init(0),

    /// Length of the most recently committed version.
    pub fn size(self: *const Record) u64 {
        return self.length;
    }

    fn destroy(self: *Record, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.destroy(self);
    }

    fn detach(self: *Record) void {
        const records = &self.parent.records;
        _ = records.orderedRemove(mem.indexOfScalar(*Record, records.items, self).?);
    }

    fn removable(self: *Record, directory: bool) Error!void {
        if (self.subdir) |dir| {
            if (!directory) return error.IsADirectory;
            if (dir.records.items.len != 0) return error.NotEmpty;
        } else if (directory) return error.NotADirectory;
        if (self.readonly) return error.PermissionDenied;
        if (self.handles.load(.acquire) != 0) return error.Busy;
    }
};

/// Directory records keep no borrowed pointers to library buffers.
pub const Directory = struct {
    node: std.DoublyLinkedList.Node = .{},
    owner: ?*Record = null,
    records: std.ArrayList(*Record) = .empty,

    fn parent(self: *Directory) ?*Directory {
        return if (self.owner) |r| r.parent else null;
    }

    fn find(self: *Directory, name: []const u8) ?*Record {
        for (self.records.items) |record| {
            if (std.ascii.eqlIgnoreCase(name, record.name) or
                std.ascii.eqlIgnoreCase(name, mem.sliceTo(&record.alias, 0))) return record;
        }
        return null;
    }

    fn prepare(self: *Directory, allocator: Allocator, name: []const u8) Error!*Record {
        try self.records.ensureUnusedCapacity(allocator, 1);
        const r = try allocator.create(Record);
        errdefer allocator.destroy(r);
        r.* = .{ .parent = self, .name = try allocator.dupe(u8, name), .ino = fs_records.allocIno() };
        return r;
    }
};

/// One private filesystem, indexed namespace and durable write boundary.
pub const Volume = struct {
    allocator: Allocator,
    storage: Storage,
    fs: driver = undefined,
    root: *Directory = undefined,
    dirs: std.DoublyLinkedList = .{},
    recovery: Storage.Recovery = .clean,
    free: u32 = 0,
    failed: bool = false,
    clock: ?*const fn () fields.Stamp = null,
    root_times: fields.Times = .{},
    entry: driver.Entry = undefined,

    /// Load all records iteratively so directory depth cannot consume the kernel stack.
    pub fn mount(allocator: Allocator, disk: block.Device) Error!*Volume {
        const self = try inspect(allocator, disk);
        errdefer self.deinit();
        try self.storage.recover();
        return self;
    }

    /// Build the projected namespace without modifying the underlying media.
    pub fn inspect(allocator: Allocator, disk: block.Device) Error!*Volume {
        const self = try allocator.create(Volume);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .storage = try Storage.open(allocator, disk) };
        errdefer self.storage.deinit();
        try self.fs.mount(&self.storage);
        errdefer self.fs.deinit();
        const detailed = self.fs.family == .fat32 and self.storage.tail != null;
        if (detailed) {
            const report = audit.inspectProjected(allocator, self.storage.view()) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.IoError;
            if (report.status != .clean or report.free_clusters != self.fs.free) return error.IoError;
        }
        // The detailed FAT32 scan already checked every sector and cluster.
        const bits = try allocator.alloc(u8, if (detailed) 0 else (self.fs.clusters + 7) / 8);
        defer allocator.free(bits);
        @memset(bits, 0);
        var owners: driver.Claims = .{ .bits = bits };
        if (!detailed) try self.fs.claim(null, &owners);
        self.free = self.fs.free;
        self.recovery = self.storage.recovery;
        self.root = try self.addDirectory(null);
        errdefer self.clear();
        var pending = self.dirs.first;
        while (pending) |node| : (pending = node.next) {
            const dir: *Directory = @fieldParentPtr("node", node);
            try self.load(dir, if (detailed) null else &owners);
        }
        if (!detailed) try self.fs.verify(owners);
        return self;
    }

    /// Release the volume after the last vnode drops its root reference.
    pub fn deinit(self: *Volume) void {
        self.clear();
        self.fs.deinit();
        self.storage.deinit();
        self.allocator.destroy(self);
    }

    fn addDirectory(self: *Volume, owner: ?*Record) Error!*Directory {
        const dir = try self.allocator.create(Directory);
        dir.* = .{ .owner = owner };
        self.dirs.append(&dir.node);
        return dir;
    }

    fn drop(self: *Volume, dir: *Directory) void {
        self.dirs.remove(&dir.node);
        for (dir.records.items) |r| r.destroy(self.allocator);
        dir.records.deinit(self.allocator);
        self.allocator.destroy(dir);
    }

    fn clear(self: *Volume) void {
        while (self.dirs.first) |n| self.drop(@fieldParentPtr("node", n));
    }

    // Use committed parent names each time. A directory move therefore
    // cannot leave a stale path in a child file descriptor or mmap cache.
    fn path(self: *Volume, dir: *Directory, name: []const u8) Error![:0]u8 {
        var len: usize = 3 + name.len;
        var p = dir;
        while (p.owner) |r| : (p = r.parent) len += r.name.len + 1;
        if (len > 4096) return error.NameTooLong;
        const result = try self.allocator.allocSentinel(u8, len, 0);
        result[0..2].* = self.fs.prefix();
        var i = len - name.len;
        @memcpy(result[i..], name);
        i -= 1;
        result[i] = '/';
        p = dir;
        while (p.owner) |r| : (p = r.parent) {
            i -= r.name.len;
            @memcpy(result[i..][0..r.name.len], r.name);
            i -= 1;
            result[i] = '/';
        }
        return result;
    }

    fn load(self: *Volume, dir: *Directory, claims: ?*driver.Claims) Error!void {
        const full = try self.path(dir, "");
        defer self.allocator.free(full);
        var cursor: u32 = 0;
        const info = &self.entry;
        while (try self.fs.next(full, &cursor, info)) {
            if (claims) |owners| try self.fs.claim(info, owners);
            const name = mem.sliceTo(&info.name, 0);
            try names.validate(name);
            const alias = mem.sliceTo(&info.alias, 0);
            if (dir.find(name) != null or (alias.len != 0 and dir.find(alias) != null)) return error.IoError;
            const record = try dir.prepare(self.allocator, name);
            errdefer record.destroy(self.allocator);
            record.index = info.index;
            record.readonly = info.readonly != 0;
            record.long_name = info.has_long_name != 0;
            record.alias = info.alias;
            record.times = dates.load(&info.dates);
            if (info.directory != 0) record.subdir = try self.addDirectory(record) else record.length = info.size;
            dir.records.appendAssumeCapacity(record);
        }
    }

    /// Match short aliases as well as long UTF-8 names.
    pub fn lookup(self: *Volume, dir: *Directory, name: []const u8) Error!*Record {
        if (self.failed) return error.IoError;
        try names.validate(name);
        if (dir.find(name)) |r| return r;
        // Delegate non-ASCII case folding to FatFs's Unicode table.
        const ascii = for (name) |c| {
            if (c >= 128) break false;
        } else true;
        if (ascii) return error.NotFound;
        const full = try self.path(dir, name);
        defer self.allocator.free(full);
        try self.fs.info(full, &self.entry);
        for (dir.records.items) |r| if (r.index == self.entry.index) return r;
        return error.IoError;
    }

    /// Configure persistent filesystem timestamps using the guest wall clock.
    pub fn useClock(self: *Volume, clock: *const fn () fields.Stamp) void {
        self.clock = clock;
        self.root_times.change = clock();
    }

    /// Flush the device even when no metadata is dirty.
    pub fn sync(self: *Volume) Error!void {
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        try self.storage.disk.flush();
    }

    fn begin(self: *Volume) Error!void {
        if (self.failed) return error.IoError;
        self.fs.begin(self.free);
    }

    fn commit(self: *Volume) Error!void {
        const free = try self.fs.finish();
        self.storage.commit() catch |err| {
            if (err == error.IoError) self.failed = true;
            return err;
        };
        self.free = free;
    }

    fn stamp(self: *Volume, full: [:0]const u8, times: fields.Times, mask: u8) Error!void {
        var data: names.Entry = @splat(0);
        dates.store(&data, times, .{ .birth = mask & 1 != 0 and times.birth != null, .access = mask & 2 != 0, .modify = mask & 4 != 0 });
        try self.fs.stamp(full, &data, mask);
    }

    fn parentTimes(self: *Volume, dir: *Directory) *fields.Times {
        return if (dir.owner) |r| &r.times else &self.root_times;
    }

    fn membership(self: *Volume, dir: *Directory, now: ?fields.Stamp) Error!fields.Times {
        var t = self.parentTimes(dir).*;
        if (now) |when| {
            t.modify = dates.modify(when);
            t.change = when;
            if (dir.owner) |r| {
                const full = try self.path(r.parent, r.name);
                defer self.allocator.free(full);
                try self.stamp(full, t, 4);
            }
        }
        return t;
    }

    /// Access dates advance at most once per UTC day on guest reads.
    pub fn accessed(self: *Volume, r: ?*Record) Error!void {
        if (self.failed) return error.IoError;
        const clock = self.clock orelse return;
        if (r) |rec| if (rec.readonly) return;
        const old = if (r) |rec| &rec.times else &self.root_times;
        var t = old.*;
        t.read(clock());
        t.access = dates.access(t.access);
        if (t.access.sec == old.access.sec) return;
        if (r) |rec| try self.changeTimes(rec, t, 2);
        old.access = t.access;
    }

    /// Persist selected time fields together and preserve omitted fields.
    pub fn setTimes(self: *Volume, r: ?*Record, update: fields.Update) Error!void {
        if (self.failed) return error.IoError;
        if (update.omitted()) return;
        if (r) |rec| if (rec.readonly) return error.PermissionDenied;
        const clock = self.clock orelse return error.NotSupported;
        const old = if (r) |rec| &rec.times else &self.root_times;
        var t = old.*;
        t.apply(update, clock());
        if (update.access != .keep) t.access = dates.access(t.access);
        if (update.modify != .keep) t.modify = dates.modify(t.modify);
        var mask: u8 = 0;
        if (t.access.sec != old.access.sec) mask |= 2;
        if (t.modify.sec != old.modify.sec) mask |= 4;
        if (r) |rec| if (mask != 0) try self.changeTimes(rec, t, mask);
        old.* = t;
    }

    fn changeTimes(self: *Volume, r: *Record, t: fields.Times, mask: u8) Error!void {
        const full = try self.path(r.parent, r.name);
        defer self.allocator.free(full);
        try self.begin();
        errdefer self.fs.abort();
        try self.stamp(full, t, mask);
        try self.commit();
    }

    /// Create a name and publish the cached identity after its parent and child are durable.
    pub fn create(self: *Volume, dir: *Directory, name: []const u8, is_dir: bool) Error!*Record {
        try names.validate(name);
        if (dir.find(name) != null) return error.AlreadyExists;
        const r = try dir.prepare(self.allocator, name);
        errdefer r.destroy(self.allocator);
        if (is_dir) r.subdir = try self.addDirectory(r);
        errdefer if (r.subdir) |child| self.drop(child);
        const full = try self.path(dir, name);
        defer self.allocator.free(full);
        try self.begin();
        errdefer self.fs.abort();
        try self.fs.create(full, is_dir);
        try self.fs.info(full, &self.entry);
        r.index = self.entry.index;
        r.alias = self.entry.alias;
        r.long_name = self.entry.has_long_name != 0;
        const now = if (self.clock) |clock| clock() else null;
        if (now) |when| {
            r.times = dates.create(when);
            try self.stamp(full, r.times, 7);
        } else r.times = dates.load(&self.entry.dates);
        const t = try self.membership(dir, now);
        try self.commit();
        self.parentTimes(dir).* = t;
        dir.records.appendAssumeCapacity(r);
        return r;
    }

    fn retire(self: *Volume, r: *Record) void {
        if (r.subdir) |child| self.drop(child);
        r.detach();
        r.destroy(self.allocator);
    }

    /// Delete only an empty directory or closed regular file.
    pub fn unlink(self: *Volume, dir: *Directory, name: []const u8, is_dir: bool) Error!void {
        const r = try self.lookup(dir, name);
        try r.removable(is_dir);
        const full = try self.path(dir, r.name);
        defer self.allocator.free(full);
        try self.begin();
        errdefer self.fs.abort();
        try self.fs.unlink(full);
        const t = try self.membership(dir, if (self.clock) |clock| clock() else null);
        try self.commit();
        self.parentTimes(dir).* = t;
        self.retire(r);
    }

    /// Keep the source inode, handles and cache while exchanging directory entries.
    pub fn rename(self: *Volume, from: *Directory, old: []const u8, to: *Directory, name: []const u8, exclusive: bool) Error!void {
        const src = try self.lookup(from, old);
        const dst = self.lookup(to, name) catch |e| if (e == error.NotFound) null else return e;
        if (exclusive and dst != null) return error.AlreadyExists;
        if (dst == src and mem.eql(u8, src.name, name)) return;
        if (src.readonly) return error.PermissionDenied;
        const victim = if (dst == src) null else dst;
        if (src.subdir) |child| {
            var ancestor: ?*Directory = to;
            while (ancestor) |dir| : (ancestor = dir.parent()) {
                if (dir == child) return error.InvalidPath;
            }
        }
        if (victim) |target| try target.removable(src.subdir != null);
        const old_path = try self.path(from, src.name);
        defer self.allocator.free(old_path);
        const new_path = try self.path(to, name);
        defer self.allocator.free(new_path);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        if (to != from) try to.records.ensureUnusedCapacity(self.allocator, 1);
        try self.begin();
        errdefer self.fs.abort();
        if (victim != null) try self.fs.unlink(new_path);
        try self.fs.rename(old_path, new_path);
        try self.fs.info(new_path, &self.entry);
        const now = if (self.clock) |clock| clock() else null;
        const a = try self.membership(from, now);
        const b = if (to != from) try self.membership(to, now) else a;
        try self.commit();
        self.parentTimes(from).* = a;
        self.parentTimes(to).* = b;
        if (victim) |target| self.retire(target);
        src.detach();
        self.allocator.free(src.name);
        src.name = owned;
        src.parent = to;
        src.index = self.entry.index;
        src.alias = self.entry.alias;
        src.long_name = self.entry.has_long_name != 0;
        if (now) |when| src.times.change = when;
        to.records.appendAssumeCapacity(src);
    }

    /// Read committed bytes. Guest read timestamps are charged by the VFS.
    pub fn read(self: *Volume, r: *Record, offset: u64, dst: []u8) Error!usize {
        if (self.failed) return error.IoError;
        if (r.subdir != null) return error.IsADirectory;
        if (offset >= r.length or dst.len == 0) return 0;
        const full = try self.path(r.parent, r.name);
        defer self.allocator.free(full);
        return self.fs.read(full, offset, dst);
    }

    fn capacity(self: *Volume, r: *Record, end: u64) Error!void {
        const unit = @as(u64, self.fs.unit) * 512;
        if (end > std.math.maxInt(u32) and self.fs.family != .exfat) return error.NoSpace;
        if (end > self.storage.disk.sectors * 512) return error.NoSpace;
        const need = (end + unit - 1) / unit;
        const have = (r.length + unit - 1) / unit;
        if (need -| have > self.free) return error.NoSpace;
    }

    fn change(self: *Volume, r: *Record, offset: u64, src: ?[]const u8) Error!void {
        const full = try self.path(r.parent, r.name);
        defer self.allocator.free(full);
        try self.begin();
        errdefer self.fs.abort();
        try self.fs.write(full, offset, src);
        var t = r.times;
        if (self.clock) |clock| {
            t.change = clock();
            t.modify = dates.modify(t.change);
            // FatFs clears access on a write. Keep the last guest read day.
            try self.stamp(full, t, 6);
        }
        try self.commit();
        r.times = t;
        r.length = if (src) |data| @max(r.length, offset + data.len) else offset;
    }

    /// Zero-fill logical gaps. Limit each publication to one VM page of payload.
    pub fn write(self: *Volume, r: *Record, offset: u64, src: []const u8) Error!usize {
        if (self.failed) return error.IoError;
        if (r.subdir != null) return error.IsADirectory;
        if (r.readonly) return error.PermissionDenied;
        if (src.len == 0) return 0;
        try self.capacity(r, std.math.add(u64, offset, src.len) catch return error.NoSpace);
        var done: usize = 0;
        while (done < src.len) {
            const n = @min(src.len - done, 4096);
            self.change(r, offset + done, src[done..][0..n]) catch |e| {
                if (done != 0) return done;
                return e;
            };
            done += n;
        }
        return done;
    }

    /// Resize one file, committing the timestamps and new length together.
    pub fn resize(self: *Volume, r: *Record, len: u64) Error!void {
        if (self.failed) return error.IoError;
        if (r.subdir != null) return error.IsADirectory;
        if (r.readonly) return error.PermissionDenied;
        if (len == r.length) return;
        try self.capacity(r, len);
        try self.change(r, len, null);
    }

    /// Support O_TRUNC under the same volume mutex as ordinary resizing.
    pub fn truncate(self: *Volume, r: *Record) Error!void {
        return self.resize(r, 0);
    }
};
