//! Layer 3 lwext4 adapter for ext2, ext3 and ext4. A volume is borrowed by
//! one thread under the VFS mount mutex. Library buffers and all writes are
//! private to that operation until commit. No C objects cross this module.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const mem = std.mem;
const journal = @import("block_journal.zig");
const Page = journal.Page;
const Memory = @import("ext_memory.zig").Memory;
/// Private pages for an open file whose last directory entry is gone.
pub const Detached = @import("ext_memory.zig").Pages;
const Allocator = mem.Allocator;

/// Transaction and formatter granularity, independent of imported block size.
pub const block_size: u32 = 4096;
/// Sparse logical lengths can span a full 4 KiB block group.
pub const max_size: u64 = 128 * 1024 * 1024;
/// Inode reserved by ext2 for the filesystem root.
pub const root: u32 = 2;
/// Supported on-disk directory types. Values follow ext2 file_type.
pub const Kind = enum(u8) { file = 1, directory = 2, socket = 6, symlink = 7 };
/// Errors that may abort a staged operation.
pub const Error = error{
    IoError,
    InvalidVolume,
    UnsupportedFormat,
    NoSpace,
    InvalidPath,
    FileTooLarge,
    NotFound,
    AlreadyExists,
    NotADirectory,
    IsADirectory,
    NotEmpty,
    OutOfMemory,
    NameTooLong,
    PermissionDenied,
};
const Block = journal.Block;
const sectors = block_size / @sizeOf(block.Sector);
const first_inode = 11;
const max_blocks = 262144;
const max_inodes = 65536;

comptime {
    _ = @import("fs_runtime.zig");
}

const Session = opaque {};
const Geometry = extern struct {
    bytes: u64,
    inodes: u32,
    unit: u32,
    family: u32,
    uuid: [16]u8,
};
const Info = extern struct {
    mode: u16,
    links: u16,
    size: u32,
    sectors_used: u32,
    access: u32,
    modify: u32,
    change: u32,
};
const Record = extern struct {
    offset: u64 = 0,
    ino: u32 = 0,
    len: u16 = 0,
    kind: u8 = 0,
    name: [255]u8 = undefined,
};

extern fn cater_ext_level() c_int;
extern fn cater_ext_probe(*const [1024]u8, *Geometry) c_int;
extern fn cater_ext_format(*Port, u64, *const [16]u8, c_int, u32) c_int;
extern fn cater_ext_memory_bitmap(*Session, *u32) c_int;
extern fn cater_ext_open(*Port, u64, **Session) c_int;
extern fn cater_ext_close(*Session) void;
extern fn cater_ext_flush(*Session) c_int;
extern fn cater_ext_stat(*Session, u32, *Info) c_int;
extern fn cater_ext_metadata(*Session, u32, c_int, u32, u32, u32) c_int;
extern fn cater_ext_lookup(*Session, u32, [*]const u8, u32, *u32) c_int;
extern fn cater_ext_next(*Session, u32, *Record) c_int;
extern fn cater_ext_link(*Session, u32, [*:0]const u8, u32, *u32, u8, u32, u32, bool) c_int;
extern fn cater_ext_symlink(*Session, u32, [*]const u8, u32) c_int;
extern fn cater_ext_drop(*Session, u32, [*]const u8, u32, u32, u32, bool) c_int;
extern fn cater_ext_read(*Session, u32, u64, [*]u8, usize, *usize) c_int;
extern fn cater_ext_next_data(*Session, u32, *u32, u32) c_int;
extern fn cater_ext_write(*Session, u32, u64, ?[*]const u8, usize, u32) c_int;
extern fn cater_ext_maps(*Session, [*]u8, u32) c_int;

fn check(rc: c_int) Error!void {
    return switch (rc) {
        0 => {},
        1, 13 => error.PermissionDenied,
        2 => error.NotFound,
        5 => error.IoError,
        12 => error.OutOfMemory,
        17 => error.AlreadyExists,
        20 => error.NotADirectory,
        21 => error.IsADirectory,
        27 => error.FileTooLarge,
        28, 31 => error.NoSpace,
        39 => error.NotEmpty,
        30, 95 => error.UnsupportedFormat,
        else => error.InvalidVolume,
    };
}

const Port = struct {
    disk: block.Device,
    owner: ?*Volume = null,
    failure: ?Error = null,

    fn io(self: *Port, first: u64, data: []block.Sector, write: bool) Error!void {
        if (self.failure) |e| return e;
        if (first > self.disk.sectors or data.len > self.disk.sectors - first) return error.IoError;
        for (data, 0..) |*part, i| {
            const n = first + i;
            if (self.owner) |volume| {
                const page = try volume.page(@intCast(n / sectors), write);
                const piece = page[n % sectors * 512 ..][0..512];
                if (write) piece.* = part.* else part.* = piece.*;
            } else if (write) try self.disk.write(n, part) else try self.disk.read(n, part);
        }
    }

    fn result(self: *Port, rc: c_int) Error!void {
        if (self.failure) |e| return e;
        return check(rc);
    }
};

export fn cater_ext_io(port: *Port, first: u64, count: u32, data: [*]block.Sector, write: bool) c_int {
    port.io(first, data[0..count], write) catch |e| {
        port.failure = e;
        return 5;
    };
    return 0;
}

/// On-disk family selected by the formatter or detected during mount.
pub const Family = enum(u32) { ext2 = 2, ext3 = 3, ext4 = 4 };

/// Whether the linked library contains both GPL filesystem modules.
pub fn hasExt4() bool {
    return cater_ext_level() == 4;
}

/// Recognize the shared magic before choosing a writable driver.
pub fn present(disk: block.Device) Error!bool {
    var sb: block.Sector = undefined;
    try disk.read(2, &sb);
    return mem.readInt(u16, sb[56..58], .little) == 0xef53;
}

/// Format only a fresh, caller-owned device. Never invoked on mount.
pub fn format(disk: block.Device, family: Family, uuid: [16]u8) Error!void {
    return formatDevice(disk, family, uuid, 1024);
}

fn formatDevice(disk: block.Device, family: Family, uuid: [16]u8, inodes: u32) Error!void {
    const total = disk.sectors / sectors;
    const minimum: u32 = if (family == .ext2) 256 else 2048;
    if (total < minimum or total > max_blocks or disk.sectors % sectors != 0) return error.UnsupportedFormat;
    var port: Port = .{ .disk = disk };
    try port.result(cater_ext_format(&port, disk.sectors, &uuid, @intCast(@backingInt(family)), inodes));
    try disk.flush();
}

fn transfer(disk: block.Device, index: u32, buf: *Block, write: bool) Error!void {
    try journal.transfer(disk, @as(u64, index) * sectors, buf, write);
}

/// Geometry and recovery state of an audited disk.
pub const Report = struct {
    family: Family,
    unit: u32,
    blocks: u32,
    inodes: u32,
    uuid: [16]u8,
    protected: bool,
    pending: u32,
};

/// Fields shared by the namespace adapter and consistency checker.
pub const Stat = struct {
    kind: Kind,
    mode: u16,
    links: u16,
    size: u32,
    sectors_used: u32,
    access: u32,
    modify: u32,
    change: u32,
};

/// Directory names are borrowed until the next directory operation.
pub const Entry = struct {
    ino: u32,
    kind: Kind,
    name: []const u8,
};

/// Mounted state. A failed device commit freezes subsequent writes.
pub const Volume = struct {
    allocator: Allocator,
    disk: block.Device,
    blocks: u32,
    count: u32,
    family: Family,
    unit: u32,
    port: Port,
    session: ?*Session = null,
    record: Record = .{},
    log: journal.Log,
    cache: []?*Page,
    head: ?*Page = null,
    failed: bool = false,
    memory: ?*Memory = null,

    /// Load and validate the volume geometry before any modification.
    pub fn mount(allocator: Allocator, disk: block.Device) Error!*Volume {
        return load(allocator, disk, true);
    }

    /// Construct a fresh, private ext2 volume backed by sparse RAM.
    /// There is no journal or external medium to replay after a restart.
    pub fn temporary(allocator: Allocator) Error!*Volume {
        const memory = try Memory.create(allocator);
        errdefer memory.destroy();
        const disk = memory.device();
        formatDevice(disk, .ext2, @splat(0), 4096) catch |err| {
            if (memory.exhausted) return error.OutOfMemory;
            return err;
        };
        const volume = try mount(allocator, disk);
        errdefer {
            volume.memory = null;
            volume.deinit();
        }
        var bitmap: u32 = 0;
        try volume.port.result(cater_ext_memory_bitmap(try volume.backend(), &bitmap));
        try memory.seal(volume.blocks, bitmap);
        volume.memory = memory;
        // Recovery directories have no meaning on a volatile mount.
        try volume.unlink(root, "lost+found", true, 0);
        try volume.chmod(root, 0o777, 0);
        try volume.commit();
        volume.finish();
        return volume;
    }

    /// Verify a pending transaction without clearing it or writing the device.
    pub fn inspect(allocator: Allocator, disk: block.Device) Error!Report {
        const v = try load(allocator, disk, false);
        defer v.deinit();
        return .{ .family = v.family, .unit = v.unit, .blocks = v.blocks, .inodes = v.count, .uuid = v.log.uuid, .protected = v.log.protected, .pending = v.log.pending };
    }

    /// Export the audited projection, including pending redo blocks. The
    /// caller supplies a fresh output device. The source remains read-only.
    pub fn copyTo(allocator: Allocator, disk: block.Device, dest: block.Device, scratch: *Block) Error!void {
        const v = try load(allocator, disk, false);
        defer v.deinit();
        if (dest.sectors != v.log.base and dest.sectors != v.log.base + journal.tail_sectors) return error.InvalidVolume;
        for (0..v.blocks) |i| {
            const id: u32 = @intCast(i);
            const data = if (v.cache[i]) |p| &p.data else blk: {
                try transfer(disk, id, scratch, false);
                break :blk scratch;
            };
            try transfer(dest, id, data, true);
        }
        try dest.flush();
        if (dest.sectors != v.log.base) try journal.Log.initialize(dest, v.blocks, v.log.uuid);
    }

    fn load(allocator: Allocator, disk: block.Device, replay: bool) Error!*Volume {
        var sb: [1024]u8 = undefined;
        try disk.read(2, sb[0..512]);
        try disk.read(3, sb[512..1024]);
        var geometry: Geometry = undefined;
        try check(cater_ext_probe(&sb, &geometry));
        if (geometry.bytes % block_size != 0 or geometry.bytes / block_size > max_blocks or
            geometry.bytes < 64 * block_size or geometry.inodes < first_inode or geometry.inodes > max_inodes)
            return error.UnsupportedFormat;
        const blocks: u32 = @intCast(geometry.bytes / block_size);
        const log = try journal.Log.open(disk, blocks, geometry.uuid);
        const volume = try allocator.create(Volume);
        errdefer allocator.destroy(volume);
        const cache = try allocator.alloc(?*Page, blocks);
        errdefer allocator.free(cache);
        @memset(cache, null);
        volume.* = .{
            .allocator = allocator,
            .disk = disk,
            .blocks = blocks,
            .count = geometry.inodes,
            .family = @fromBackingInt(@intCast(geometry.family)),
            .unit = geometry.unit,
            .cache = cache,
            .log = log,
            .port = .{ .disk = disk, .owner = volume },
        };
        errdefer volume.finish();
        try log.project(disk, allocator, cache, &volume.head);
        if (cache[0]) |p| {
            var projected: Geometry = undefined;
            try check(cater_ext_probe(p.data[1024..2048], &projected));
            if (!mem.eql(u8, &projected.uuid, &geometry.uuid) or projected.bytes != geometry.bytes or
                projected.inodes != geometry.inodes or projected.family != geometry.family or
                projected.unit != geometry.unit) return error.InvalidVolume;
        }
        volume.audit() catch |err| {
            // lwext4 reports a malformed directory record as EIO too.
            // Device errors always leave the originating port fault.
            if (err == error.IoError and volume.port.failure == null) return error.InvalidVolume;
            return err;
        };
        // Looking up a lazy block group can make lwext4 initialize it.
        // Only CRC-covered images may be copied or replayed. Discard any
        // cache side effects and revalidate the published payload first.
        volume.finish();
        if (log.pending != 0) try log.project(disk, allocator, cache, &volume.head);
        if (replay) {
            if (log.pending != 0) try log.apply(disk, volume.head);
            volume.finish();
        }
        return volume;
    }

    fn backend(self: *Volume) Error!*Session {
        if (self.failed) return error.IoError;
        if (self.session) |s| return s;
        var s: *Session = undefined;
        const rc = cater_ext_open(&self.port, self.log.base, &s);
        if (rc == 0) self.session = s;
        try self.port.result(rc);
        return s;
    }

    /// Release temporary blocks and the block index after the last use.
    pub fn deinit(self: *Volume) void {
        self.finish();
        if (self.memory) |memory| memory.destroy();
        self.allocator.free(self.cache);
        self.allocator.destroy(self);
    }

    fn page(self: *Volume, n: u32, writable: bool) Error!*Block {
        if (self.failed) return error.IoError;
        if (n >= self.blocks) return error.InvalidVolume;
        const p = self.cache[n] orelse blk: {
            const p = try self.allocator.create(Page);
            errdefer self.allocator.destroy(p);
            p.* = .{ .next = self.head, .index = n };
            if (self.memory) |memory| {
                memory.pages.read(@as(u64, n) * block_size, &p.data);
            } else try transfer(self.disk, n, &p.data, false);
            self.head = p;
            self.cache[n] = p;
            break :blk p;
        };
        if (writable) p.dirty = true;
        return &p.data;
    }

    /// Release transaction buffers after a read, a commit or an aborted edit.
    pub fn finish(self: *Volume) void {
        if (self.session) |s| cater_ext_close(s);
        self.session = null;
        self.port.failure = null;
        while (self.head) |p| {
            self.head = p.next;
            self.cache[p.index] = null;
            self.allocator.destroy(p);
        }
    }

    /// Complete all staged writes before reporting success to the VFS.
    /// A transport failure may leave partial data. Never write through
    /// an uncertain allocation map again in this mount.
    pub fn commit(self: *Volume) Error!void {
        if (self.failed) return error.IoError;
        if (self.session) |s| try self.port.result(cater_ext_flush(s));
        if (self.memory) |memory| return memory.commit(self.head, self.cache[memory.bitmap]);
        const result = if (self.log.protected) self.log.commit(self.disk, self.head) else self.commitRaw();
        result catch |err| {
            if (err == error.IoError) self.failed = true;
            return err;
        };
    }

    // Only ext defines this superblock state bit. An interrupted raw disk
    // needs an offline check even when the first page was part of the edit.
    fn markRaw(self: *Volume, clean: bool) Error!void {
        var sb: block.Sector = undefined;
        try self.disk.read(2, &sb);
        mem.writeInt(u16, sb[58..60], @intFromBool(clean), .little);
        try self.disk.write(2, &sb);
        try self.disk.flush();
    }

    fn commitRaw(self: *Volume) Error!void {
        var dirty = false;
        var ptr = self.head;
        while (ptr) |p| : (ptr = p.next) {
            if (!p.dirty) continue;
            if (!dirty) try self.markRaw(false);
            dirty = true;
            if (p.index == 0) {
                const state = p.data[1024 + 58 ..][0..2].*;
                defer p.data[1024 + 58 ..][0..2].* = state;
                @memset(p.data[1024 + 58 ..][0..2], 0);
                try transfer(self.disk, 0, &p.data, true);
            } else try transfer(self.disk, p.index, &p.data, true);
        }
        if (dirty) {
            try self.disk.flush();
            try self.markRaw(true);
        }
    }

    /// Fetch a snapshot without exposing library inode buffers.
    pub fn stat(self: *Volume, ino: u32) Error!Stat {
        if (ino == 0 or ino > self.count) return error.InvalidVolume;
        var info: Info = undefined;
        try self.port.result(cater_ext_stat(try self.backend(), ino, &info));
        return .{
            .kind = switch (info.mode & 0o170000) {
                0o100000 => .file,
                0o040000 => .directory,
                0o120000 => .symlink,
                0o140000 => .socket,
                else => return error.UnsupportedFormat,
            },
            .mode = info.mode & 0o7777,
            .links = info.links,
            .size = info.size,
            .sectors_used = info.sectors_used,
            .access = info.access,
            .modify = info.modify,
            .change = info.change,
        };
    }

    /// Return only the visible prefix. Holes are zero-filled by lwext4.
    pub fn read(self: *Volume, ino: u32, offset: u64, dst: []u8) Error!usize {
        const info = try self.stat(ino);
        if (info.kind == .directory) return error.IsADirectory;
        if (offset >= info.size or dst.len == 0) return 0;
        var n: usize = 0;
        try self.port.result(cater_ext_read(try self.backend(), ino, offset, dst.ptr, dst.len, &n));
        return n;
    }

    /// Snapshot an open file before starting a last-unlink or replacement
    /// transaction. Call only with a clean session and the mount mutex held.
    pub fn preserve(self: *Volume, ino: u32) Error!Detached {
        var result: Detached = .{};
        errdefer result.deinit(self.allocator);
        defer self.finish();
        const info = try self.stat(ino);
        if (info.kind == .directory) return error.IsADirectory;
        if (info.size > max_size) return error.FileTooLarge;
        const end = (info.size + self.unit - 1) / self.unit;
        var cursor: u32 = 0;
        var copied: usize = 0;
        while (cursor < end) {
            // Fast symlinks store their bytes inside the inode itself.
            if (info.kind == .file) {
                try self.port.result(cater_ext_next_data(try self.backend(), ino, &cursor, end));
                if (cursor == end) break;
            }
            const index = cursor * self.unit / block_size;
            const offset = index * block_size;
            const data = try result.add(self.allocator, index);
            const n = @min(info.size - offset, block_size);
            if (try self.read(ino, offset, data[0..n]) != n) return error.IoError;
            cursor = (index + 1) * (block_size / self.unit);
            // Read-only batches bound the transaction cache while the
            // namespace remains stable across the entire copy.
            copied += 1;
            if (copied % 64 == 0) self.finish();
        }
        return result;
    }

    /// Stage a regular file write, allowing holes up to the VFS limit.
    pub fn write(self: *Volume, ino: u32, offset: u64, bytes: []const u8, now: u32) Error!void {
        if (offset > max_size or bytes.len > max_size - offset) return error.FileTooLarge;
        if ((try self.stat(ino)).kind != .file) return error.InvalidPath;
        if (bytes.len != 0) try self.port.result(cater_ext_write(try self.backend(), ino, offset, bytes.ptr, bytes.len, now));
    }

    /// Truncate or extend a file without allocating data for holes.
    pub fn truncate(self: *Volume, ino: u32, size: u64, now: u32) Error!void {
        if (size > max_size) return error.FileTooLarge;
        if ((try self.stat(ino)).kind != .file) return error.InvalidPath;
        try self.port.result(cater_ext_write(try self.backend(), ino, size, null, 0, now));
    }

    /// Preserve inode type and change mode bits.
    pub fn chmod(self: *Volume, ino: u32, mode: u32, now: u32) Error!void {
        try self.port.result(cater_ext_metadata(try self.backend(), ino, @intCast(mode & 0o7777), 0, 0, now));
    }

    /// Write explicit file timestamps and record metadata change time.
    pub fn setTimes(self: *Volume, ino: u32, access: u32, modify: u32, now: u32) Error!void {
        try self.port.result(cater_ext_metadata(try self.backend(), ino, -1, access, modify, now));
    }

    /// Find one component under a parent, including dot entries.
    pub fn lookup(self: *Volume, dir: u32, name: []const u8) Error!Entry {
        if (!dot(name)) try valid(name);
        if ((try self.stat(dir)).kind != .directory) return error.NotADirectory;
        var id: u32 = 0;
        try self.port.result(cater_ext_lookup(try self.backend(), dir, name.ptr, @intCast(name.len), &id));
        return .{ .ino = id, .kind = (try self.stat(id)).kind, .name = name };
    }

    fn next(self: *Volume, dir: u32, offset: *u64) Error!?Entry {
        self.record.offset = offset.*;
        try self.port.result(cater_ext_next(try self.backend(), dir, &self.record));
        const rec = &self.record;
        if (rec.ino == 0) return null;
        if (rec.offset <= offset.* or rec.ino > self.count or rec.len > 128) return error.InvalidVolume;
        offset.* = rec.offset;
        const name = rec.name[0..rec.len];
        if (mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidVolume;
        const kind = (try self.stat(rec.ino)).kind;
        if (rec.kind != 0 and rec.kind != @backingInt(kind)) return error.InvalidVolume;
        return .{ .ino = rec.ino, .kind = kind, .name = name };
    }

    /// Return the nth live user name. VFS enumeration handles dot entries.
    pub fn entryAt(self: *Volume, dir: u32, index: usize) Error!?Entry {
        var offset: u64 = 0;
        var n: usize = 0;
        while (try self.next(dir, &offset)) |entry| {
            if (dot(entry.name)) continue;
            if (index == n) return entry;
            n += 1;
        }
        return null;
    }

    /// Locate a surviving directory name after removing a hard link.
    pub fn nameOf(self: *Volume, ino: u32) Error!struct { dir: u32, name: []const u8 } {
        const imap = try self.allocationMap();
        defer self.allocator.free(imap);
        for (root..self.count + 1) |i| {
            const id: u32 = @intCast(i);
            if ((id < first_inode and id != root) or imap[id] == 0) continue;
            if ((try self.stat(id)).kind != .directory) continue;
            var offset: u64 = 0;
            while (try self.next(id, &offset)) |entry| {
                if (entry.ino == ino and !dot(entry.name)) return .{ .dir = id, .name = entry.name };
            }
        }
        return error.NotFound;
    }

    fn dot(name: []const u8) bool {
        return mem.eql(u8, name, ".") or mem.eql(u8, name, "..");
    }

    fn valid(name: []const u8) Error!void {
        if (name.len > 128) return error.NameTooLong;
        if (name.len == 0 or dot(name) or mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidPath;
    }

    fn insert(self: *Volume, dir: u32, name: []const u8, id: u32, kind: Kind, mode: u32, now: u32, moving: bool) Error!u32 {
        try valid(name);
        if (self.lookup(dir, name)) |_| return error.AlreadyExists else |e| if (e != error.NotFound) return e;
        var ino = id;
        var buf: [129]u8 = undefined;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        try self.port.result(cater_ext_link(try self.backend(), dir, buf[0..name.len :0].ptr, @intCast(name.len), &ino, @backingInt(kind), mode, now, moving));
        return ino;
    }

    /// Create a new inode and link it in the same transaction.
    pub fn create(self: *Volume, dir: u32, name: []const u8, kind: Kind, mode: u32, target: []const u8, now: u32) Error!u32 {
        try valid(name);
        if (kind == .symlink) {
            if (target.len == 0) return error.NotFound;
            if (target.len >= self.unit) return error.NameTooLong;
            if (mem.indexOfScalar(u8, target, 0) != null) return error.InvalidPath;
        }
        const ino = try self.insert(dir, name, 0, kind, mode, now, false);
        if (kind == .symlink) try self.port.result(cater_ext_symlink(try self.backend(), ino, target.ptr, @intCast(target.len)));
        return ino;
    }

    /// A hard link shares the source inode, permissions and data.
    pub fn link(self: *Volume, dir: u32, name: []const u8, ino: u32, now: u32) Error!void {
        const kind = (try self.stat(ino)).kind;
        if (kind == .directory) return error.PermissionDenied;
        _ = try self.insert(dir, name, ino, kind, 0, now, false);
    }

    /// Remove one name. Callers preserve any open unlinked file in memory.
    pub fn unlink(self: *Volume, dir: u32, name: []const u8, directory: bool, now: u32) Error!void {
        try valid(name);
        const entry = try self.lookup(dir, name);
        if (entry.kind == .directory) {
            if (!directory) return error.IsADirectory;
            if (try self.entryAt(entry.ino, 0) != null) return error.NotEmpty;
        } else if (directory) return error.NotADirectory;
        try self.port.result(cater_ext_drop(try self.backend(), dir, name.ptr, @intCast(name.len), entry.ino, now, false));
    }

    /// Move a name without copying file data, repairing dot-dot and both
    /// parents' link counts when a directory crosses an inode boundary.
    pub fn rename(self: *Volume, from: u32, old: []const u8, to: u32, name: []const u8, exclusive: bool, now: u32) Error!void {
        try valid(old);
        try valid(name);
        const src = try self.lookup(from, old);
        if (src.kind == .directory) {
            var up = to;
            var left = self.count;
            while (up != root) : (left -= 1) {
                if (left == 0 or up == src.ino) return error.InvalidPath;
                up = (try self.lookup(up, "..")).ino;
            }
        }
        if (self.lookup(to, name)) |dst| {
            if (exclusive) return error.AlreadyExists;
            if (dst.ino == src.ino) return;
            try self.unlink(to, name, src.kind == .directory, now);
        } else |err| if (err != error.NotFound) return err;
        _ = try self.insert(to, name, src.ino, src.kind, 0, now, true);
        try self.port.result(cater_ext_drop(try self.backend(), from, old.ptr, @intCast(old.len), src.ino, now, true));
    }

    fn allocationMap(self: *Volume) Error![]u8 {
        const map = try self.allocator.alloc(u8, self.count + 1);
        errdefer self.allocator.free(map);
        try self.port.result(cater_ext_maps(try self.backend(), map.ptr, self.count));
        return map;
    }

    /// Validate allocation counts and directory topology using library
    /// iterators. This also checks the post-recovery view before replay.
    pub fn audit(self: *Volume) Error!void {
        const imap = try self.allocationMap();
        defer self.allocator.free(imap);
        const Ref = struct { links: u32 = 0, parent: u32 = 0, up: u32 = 0 };
        const refs = try self.allocator.alloc(Ref, self.count + 1);
        defer self.allocator.free(refs);
        @memset(refs, .{});
        refs[root].parent = root;
        var dirs: u32 = 0;

        for (1..self.count + 1) |i| {
            const ino: u32 = @intCast(i);
            if (imap[ino] == 0) {
                if (ino < first_inode) return error.InvalidVolume;
                continue;
            }
            if (ino < first_inode and ino != root) continue;
            const info = try self.stat(ino);
            if (info.size > max_size) return error.FileTooLarge;
            if (info.kind != .directory) {
                if (ino == root) return error.InvalidVolume;
                continue;
            }
            dirs += 1;
            var names: std.StringHashMapUnmanaged(void) = .empty;
            defer names.deinit(self.allocator);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var offset: u64 = 0;
            while (try self.next(ino, &offset)) |entry| {
                if ((entry.ino < first_inode and entry.ino != root) or imap[entry.ino] == 0) return error.InvalidVolume;
                const owned = try arena.allocator().dupe(u8, entry.name);
                if ((try names.getOrPut(self.allocator, owned)).found_existing) return error.InvalidVolume;
                refs[entry.ino].links += 1;
                if (mem.eql(u8, entry.name, ".")) {
                    if (entry.ino != ino) return error.InvalidVolume;
                } else if (mem.eql(u8, entry.name, "..")) {
                    refs[ino].up = entry.ino;
                } else if (entry.kind == .directory) {
                    if (refs[entry.ino].parent != 0) return error.InvalidVolume;
                    refs[entry.ino].parent = ino;
                }
            }
            if (!names.contains(".") or !names.contains("..")) return error.InvalidVolume;
        }

        for (root..self.count + 1) |i| {
            const id: u32 = @intCast(i);
            if ((id < first_inode and id != root) or imap[id] == 0) continue;
            const st = try self.stat(id);
            if (refs[id].links != st.links) return error.InvalidVolume;
            if (st.kind != .directory) continue;
            if (refs[id].parent == 0 or refs[id].parent != refs[id].up) return error.InvalidVolume;
            var up = id;
            var remaining = dirs;
            while (up != root) : (remaining -= 1) {
                if (up == 0 or remaining == 0) return error.InvalidVolume;
                up = refs[up].parent;
            }
        }
    }
};
