//! Layer 3 ext2 disk format for one block group with 4 KiB blocks.
//! The caller serializes a volume until finish. Each change
//! stages whole blocks, so an allocation or validation error can discard
//! the entire operation before issuing writes. There is no on-disk journal.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const mem = std.mem;
const Allocator = mem.Allocator;

/// Block size supported by the direct and single-indirect mapper.
pub const block_size: u32 = 4096;
/// Size limit for the supported mapping depth.
pub const max_size: u64 = (12 + block_size / 4) * block_size;
/// Inode reserved by ext2 for the filesystem root.
pub const root: u32 = 2;
/// Supported on-disk directory types. Values follow ext2 file_type.
pub const Kind = enum(u8) { file = 1, directory = 2, symlink = 7 };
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
const Block = [block_size]u8;
const sectors = block_size / @sizeOf(block.Sector);
const first_inode = 11;
const max_blocks = block_size * 8;
const max_inodes = 8192;

fn get(comptime T: type, b: []const u8, at: usize) T {
    return mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
}

fn put(comptime T: type, b: []u8, at: usize, value: T) void {
    mem.writeInt(T, b[at..][0..@sizeOf(T)], value, .little);
}

fn bit(map: []const u8, index: u32) bool {
    return map[index / 8] & (@as(u8, 1) << @intCast(index % 8)) != 0;
}

fn mark(map: []u8, index: u32, value: bool) void {
    const mask = @as(u8, 1) << @intCast(index % 8);
    if (value) map[index / 8] |= mask else map[index / 8] &= ~mask;
}

fn transfer(disk: block.Device, index: u32, buf: *Block, writable: bool) Error!void {
    for (0..sectors) |n| {
        const lba = @as(u64, index) * sectors + n;
        const sector = buf[n * 512 ..][0..512];
        if (writable) try disk.write(lba, sector) else try disk.read(lba, sector);
    }
}

/// Probe only the superblock signature. Malformed ext2 cannot fall back
/// to another writable filesystem after its signature is recognized.
pub fn present(disk: block.Device) Error!bool {
    var sb: block.Sector = undefined;
    try disk.read(2, &sb);
    return get(u16, &sb, 56) == 0xef53;
}

fn typeBits(kind: Kind) u16 {
    return switch (kind) {
        .file => 0x8000,
        .directory => 0x4000,
        .symlink => 0xa000,
    };
}

fn newInode(raw: []u8, kind: Kind, mode: u32, now: u32) void {
    @memset(raw, 0);
    put(u16, raw, 0, typeBits(kind) | @as(u16, @truncate(mode & 0o7777)));
    for ([_]usize{ 8, 12, 16 }) |at| put(u32, raw, at, now);
    put(u16, raw, 26, if (kind == .directory) 2 else 1);
}

fn encodeEntry(raw: []u8, ino: u32, kind: Kind, name: []const u8) void {
    put(u32, raw, 0, ino);
    put(u16, raw, 4, @intCast(raw.len));
    raw[6] = @intCast(name.len);
    raw[7] = @backingInt(kind);
    @memcpy(raw[8..][0..name.len], name);
}

fn dots(raw: *Block, ino: u32, parent: u32) void {
    @memset(raw, 0);
    encodeEntry(raw[0..12], ino, .directory, ".");
    encodeEntry(raw[12..], parent, .directory, "..");
}

/// Initialize a new blank device. The guest mount path never formats a disk.
pub fn format(disk: block.Device, buf: *[block_size]u8, uuid: [16]u8) Error!void {
    const total = disk.sectors / sectors;
    if (total < 256 or total > max_blocks or disk.sectors % sectors != 0) return error.UnsupportedFormat;
    const blocks: u32 = @intCast(total);
    const count: u32 = 1024;
    const inode_size: u32 = 128;
    const data = 4 + count * inode_size / block_size;
    const free = blocks - data - 1;

    @memset(buf, 0);
    const super = buf[1024..2048];
    put(u32, super, 0, count);
    put(u32, super, 4, blocks);
    put(u32, super, 12, free);
    put(u32, super, 16, count - first_inode + 1);
    put(u32, super, 24, 2);
    put(u32, super, 28, 2);
    put(u32, super, 32, max_blocks);
    put(u32, super, 36, max_blocks);
    put(u32, super, 40, count);
    put(u16, super, 54, 0xffff);
    put(u16, super, 56, 0xef53);
    put(u16, super, 58, 1);
    put(u16, super, 60, 2);
    put(u32, super, 76, 1);
    put(u32, super, 84, first_inode);
    put(u16, super, 88, inode_size);
    put(u32, super, 96, 2);
    put(u32, super, 100, 3);
    @memcpy(super[104..120], &uuid);
    @memcpy(super[120..125], "Cater");
    try transfer(disk, 0, buf, true);

    @memset(buf, 0);
    put(u32, buf, 0, 2);
    put(u32, buf, 4, 3);
    put(u32, buf, 8, 4);
    put(u16, buf, 12, @intCast(free));
    put(u16, buf, 14, count - first_inode + 1);
    put(u16, buf, 16, 1);
    try transfer(disk, 1, buf, true);
    @memset(buf, 0xff);
    for (data + 1..blocks) |n| mark(buf, @intCast(n), false);
    try transfer(disk, 2, buf, true);
    @memset(buf, 0xff);
    for (first_inode - 1..count) |n| mark(buf, @intCast(n), false);
    try transfer(disk, 3, buf, true);

    @memset(buf, 0);
    const inode = buf[inode_size .. 2 * inode_size];
    newInode(inode, .directory, 0o755, 0);
    put(u32, inode, 4, block_size);
    put(u32, inode, 28, sectors);
    put(u32, inode, 40, data);
    try transfer(disk, 4, buf, true);
    @memset(buf, 0);
    for (5..data) |n| try transfer(disk, @intCast(n), buf, true);
    dots(buf, root, root);
    try transfer(disk, data, buf, true);
    try disk.flush();
}

const Page = struct {
    next: ?*Page,
    index: u32,
    dirty: bool = false,
    data: Block = undefined,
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

fn inodeKind(raw: []const u8) Error!Kind {
    return switch (get(u16, raw, 0) & 0xf000) {
        0x8000 => .file,
        0x4000 => .directory,
        0xa000 => .symlink,
        else => error.UnsupportedFormat,
    };
}

/// A directory record borrows the transaction's block until finish.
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
    inode_size: u32,
    map: u32,
    imap: u32,
    table: u32,
    start: u32,
    cache: []?*Page,
    head: ?*Page = null,
    failed: bool = false,

    /// Load and validate the volume geometry before any modification.
    pub fn mount(allocator: Allocator, disk: block.Device) Error!*Volume {
        var sector: block.Sector = undefined;
        try disk.read(2, &sector);
        if (get(u16, &sector, 56) != 0xef53 or get(u16, &sector, 58) != 1) return error.InvalidVolume;
        if (get(u32, &sector, 24) != 2 or get(u32, &sector, 28) != 2 or
            get(u32, &sector, 20) != 0 or get(u32, &sector, 76) != 1 or
            get(u32, &sector, 84) != first_inode or get(u32, &sector, 92) != 0 or
            get(u32, &sector, 96) != 2 or get(u32, &sector, 100) & ~@as(u32, 3) != 0)
            return error.UnsupportedFormat;
        const count = get(u32, &sector, 0);
        const blocks = get(u32, &sector, 4);
        const size = get(u16, &sector, 88);
        const group_blocks = get(u32, &sector, 32);
        if ((size != 128 and size != 256) or count < first_inode or count > max_inodes or
            get(u32, &sector, 40) != count or blocks < 64 or blocks > group_blocks or
            get(u32, &sector, 36) != group_blocks or group_blocks > max_blocks or disk.sectors < blocks * sectors) return error.UnsupportedFormat;

        try disk.read(sectors, &sector);
        const map = get(u32, &sector, 0);
        const imap = get(u32, &sector, 4);
        const table = get(u32, &sector, 8);
        if (map < 2 or imap <= map or table <= imap or table >= blocks) return error.InvalidVolume;
        const start = table + (count * size + block_size - 1) / block_size;
        if (start >= blocks) return error.InvalidVolume;

        const volume = try allocator.create(Volume);
        errdefer allocator.destroy(volume);
        const cache = try allocator.alloc(?*Page, blocks);
        errdefer allocator.free(cache);
        @memset(cache, null);
        volume.* = .{
            .allocator = allocator,
            .disk = disk,
            .blocks = blocks,
            .count = count,
            .inode_size = size,
            .map = map,
            .imap = imap,
            .table = table,
            .start = start,
            .cache = cache,
        };
        defer volume.finish();
        try volume.audit();
        return volume;
    }

    /// Release temporary blocks and the block index after the last use.
    pub fn deinit(self: *Volume) void {
        self.finish();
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
            try transfer(self.disk, n, &p.data, false);
            self.head = p;
            self.cache[n] = p;
            break :blk p;
        };
        if (writable) p.dirty = true;
        return &p.data;
    }

    /// Release transaction buffers after a read, a commit or an aborted edit.
    pub fn finish(self: *Volume) void {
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
        errdefer self.failed = true;
        var p = self.head;
        while (p) |entry| : (p = entry.next) {
            if (entry.dirty) try transfer(self.disk, entry.index, &entry.data, true);
        }
        try self.disk.flush();
    }

    fn inode(self: *Volume, ino: u32, writable: bool) Error![]u8 {
        if (ino == 0 or ino > self.count or !bit(try self.page(self.imap, false), ino - 1))
            return error.InvalidVolume;
        const off = (ino - 1) * self.inode_size;
        const data = try self.page(self.table + off / block_size, writable);
        return data[off % block_size ..][0..self.inode_size];
    }

    /// Read one allocated file's attributes.
    pub fn stat(self: *Volume, ino: u32) Error!Stat {
        const raw = try self.inode(ino, false);
        return .{
            .kind = try inodeKind(raw),
            .mode = get(u16, raw, 0) & 0o7777,
            .links = get(u16, raw, 26),
            .size = get(u32, raw, 4),
            .sectors_used = get(u32, raw, 28),
            .access = get(u32, raw, 8),
            .modify = get(u32, raw, 16),
            .change = get(u32, raw, 12),
        };
    }

    fn account(self: *Volume, is_inode: bool, allocated: bool) Error!void {
        const sb = (try self.page(0, true))[1024..];
        const gd = try self.page(1, true);
        const off: usize = if (is_inode) 16 else 12;
        const old = get(u32, sb, off);
        const n = if (allocated) old - 1 else old + 1;
        put(u32, sb, off, n);
        put(u16, gd, if (is_inode) 14 else 12, @intCast(n));
    }

    fn reserve(self: *Volume, is_inode: bool) Error!u32 {
        const map = try self.page(if (is_inode) self.imap else self.map, true);
        var i = if (is_inode) @as(u32, first_inode - 1) else self.start;
        const end = if (is_inode) self.count else self.blocks;
        while (i < end) : (i += 1) {
            if (bit(map, i)) continue;
            mark(map, i, true);
            try self.account(is_inode, true);
            if (is_inode) return i + 1;
            @memset(try self.page(i, true), 0);
            return i;
        }
        return error.NoSpace;
    }

    fn discard(self: *Volume, is_inode: bool, id: u32) Error!void {
        const map = try self.page(if (is_inode) self.imap else self.map, true);
        const i = if (is_inode) id - 1 else id;
        if (!bit(map, i)) return error.InvalidVolume;
        mark(map, i, false);
        try self.account(is_inode, false);
    }

    fn updateDirectories(self: *Volume, add: bool) Error!void {
        const gd = try self.page(1, true);
        const old = get(u16, gd, 16);
        put(u16, gd, 16, if (add) old + 1 else old - 1);
    }

    fn pointer(self: *Volume, raw: []u8, slot: []u8, at: usize, allocate: bool) Error!u32 {
        const id = get(u32, slot, at);
        if (id != 0) {
            if (id < self.start or id >= self.blocks) return error.InvalidVolume;
            return id;
        }
        if (!allocate) return 0;
        const fresh = try self.reserve(false);
        put(u32, slot, at, fresh);
        put(u32, raw, 28, get(u32, raw, 28) + sectors);
        return fresh;
    }

    fn dataBlock(self: *Volume, raw: []u8, number: u32, allocate: bool) Error!u32 {
        if (number < 12) return self.pointer(raw, raw, 40 + 4 * number, allocate);
        if (number >= max_size / block_size) return error.FileTooLarge;
        const index = try self.pointer(raw, raw, 88, allocate);
        if (index == 0) return 0;
        return self.pointer(raw, try self.page(index, allocate), (number - 12) * 4, allocate);
    }

    fn clear(self: *Volume, raw: []u8, slots: []u8, at: usize) Error!void {
        const id = get(u32, slots, at);
        if (id == 0) return;
        if (id < self.start or id >= self.blocks) return error.InvalidVolume;
        try self.discard(false, id);
        put(u32, slots, at, 0);
        put(u32, raw, 28, get(u32, raw, 28) - sectors);
    }

    /// Read regular bytes or the stored target of either kind of symlink.
    pub fn read(self: *Volume, ino: u32, offset: u64, dst: []u8) Error!usize {
        const raw = try self.inode(ino, false);
        const kind = try inodeKind(raw);
        if (kind == .directory) return error.IsADirectory;
        const size = get(u32, raw, 4);
        if (offset >= size) return 0;
        const len = @min(dst.len, size - offset);
        if (kind == .symlink and size < 60) {
            @memcpy(dst[0..len], raw[40 + offset ..][0..len]);
            return len;
        }
        var pos: usize = 0;
        while (pos < len) {
            const start: u32 = @intCast(offset + pos);
            const inner = start % block_size;
            const n = @min(block_size - inner, len - pos);
            const id = try self.dataBlock(raw, start / block_size, false);
            const out = dst[pos..][0..n];
            if (id == 0) @memset(out, 0) else @memcpy(out, (try self.page(id, false))[inner..][0..n]);
            pos += n;
        }
        return len;
    }

    fn changed(raw: []u8, now: u32) void {
        put(u32, raw, 12, now);
        put(u32, raw, 16, now);
    }

    fn writeBytes(self: *Volume, raw: []u8, offset: u64, bytes: []const u8, now: u32) Error!void {
        if (bytes.len == 0) return;
        if (offset >= max_size or bytes.len > max_size - offset) return error.FileTooLarge;
        const old = get(u32, raw, 4);
        if (offset > old) try self.zeroTail(raw, old);
        var pos: usize = 0;
        while (pos < bytes.len) {
            const start: u32 = @intCast(offset + pos);
            const inner = start % block_size;
            const n = @min(block_size - inner, bytes.len - pos);
            const id = try self.dataBlock(raw, start / block_size, true);
            @memcpy((try self.page(id, true))[inner..][0..n], bytes[pos..][0..n]);
            pos += n;
        }
        put(u32, raw, 4, @intCast(@max(old, offset + bytes.len)));
        changed(raw, now);
    }

    /// Stage all bytes of a regular write. Holes do not consume blocks.
    pub fn write(self: *Volume, ino: u32, offset: u64, bytes: []const u8, now: u32) Error!void {
        const raw = try self.inode(ino, true);
        if (try inodeKind(raw) != .file) return error.IsADirectory;
        try self.writeBytes(raw, offset, bytes, now);
    }

    fn zeroTail(self: *Volume, raw: []u8, end: u32) Error!void {
        if (end % block_size == 0) return;
        const last = try self.dataBlock(raw, end / block_size, false);
        if (last != 0) @memset((try self.page(last, true))[end % block_size ..], 0);
    }

    fn resize(self: *Volume, raw: []u8, size: u32) Error!void {
        const old = get(u32, raw, 4);
        if (size < old) {
            const keep = (size + block_size - 1) / block_size;
            for (@min(keep, 12)..12) |i| try self.clear(raw, raw, 40 + 4 * i);
            const indirect = get(u32, raw, 88);
            if (indirect != 0) {
                const pointers = try self.page(indirect, true);
                for (keep -| 12..block_size / 4) |i| try self.clear(raw, pointers, 4 * i);
                if (mem.allEqual(u8, pointers, 0)) try self.clear(raw, raw, 88);
            }
        }
        try self.zeroTail(raw, @min(old, size));
        put(u32, raw, 4, size);
    }

    /// Truncate a file or extend it using sparse blocks.
    pub fn truncate(self: *Volume, ino: u32, size: u64, now: u32) Error!void {
        if (size > max_size) return error.FileTooLarge;
        const raw = try self.inode(ino, true);
        if (try inodeKind(raw) != .file) return error.IsADirectory;
        try self.resize(raw, @intCast(size));
        changed(raw, now);
    }

    /// Replace mode bits without changing the file type.
    pub fn chmod(self: *Volume, ino: u32, mode: u32, now: u32) Error!void {
        const raw = try self.inode(ino, true);
        put(u16, raw, 0, typeBits(try inodeKind(raw)) | @as(u16, @truncate(mode & 0o7777)));
        put(u32, raw, 12, now);
    }

    /// Persist second-resolution Unix times.
    pub fn setTimes(self: *Volume, ino: u32, access: u32, modify: u32, now: u32) Error!void {
        const raw = try self.inode(ino, true);
        put(u32, raw, 8, access);
        put(u32, raw, 12, now);
        put(u32, raw, 16, modify);
    }

    const Slot = struct {
        record: []u8,
        previous: ?[]u8,

        fn decode(self: Slot) Error!?Entry {
            const ino = get(u32, self.record, 0);
            if (ino == 0) return null;
            const len = self.record[6];
            if (len == 0 or len > 128 or @as(usize, len) + 8 > self.record.len) return error.InvalidVolume;
            const name = self.record[8..][0..len];
            if (mem.indexOfAny(u8, name, "/\x00") != null) return error.InvalidVolume;
            const kind: Kind = switch (self.record[7]) {
                1 => .file,
                2 => .directory,
                7 => .symlink,
                else => return error.UnsupportedFormat,
            };
            return .{ .ino = ino, .kind = kind, .name = name };
        }
    };

    const Cursor = struct {
        volume: *Volume,
        raw: []u8,
        writable: bool,
        offset: u32 = 0,
        previous: ?[]u8 = null,

        fn next(self: *Cursor) Error!?Slot {
            if (self.offset >= get(u32, self.raw, 4)) return null;
            const id = try self.volume.dataBlock(self.raw, self.offset / block_size, false);
            if (id == 0) return error.InvalidVolume;
            const start = self.offset % block_size;
            if (start == 0) self.previous = null;
            const bytes = (try self.volume.page(id, self.writable))[start..];
            if (bytes.len < 8) return error.InvalidVolume;
            const len = get(u16, bytes, 4);
            if (len < 8 or len > bytes.len or len % 4 != 0) return error.InvalidVolume;
            const slot: Slot = .{ .record = bytes[0..len], .previous = self.previous };
            self.previous = slot.record;
            self.offset += len;
            return slot;
        }
    };

    fn cursor(self: *Volume, dir: u32, write_mode: bool) Error!Cursor {
        const raw = try self.inode(dir, write_mode);
        if (try inodeKind(raw) != .directory) return error.NotADirectory;
        return .{ .volume = self, .raw = raw, .writable = write_mode };
    }

    /// Return a named directory record, including dot entries.
    pub fn lookup(self: *Volume, dir: u32, name: []const u8) Error!Entry {
        var it = try self.cursor(dir, false);
        while (try it.next()) |slot| {
            const entry = try slot.decode() orelse continue;
            if (mem.eql(u8, entry.name, name)) return entry;
        }
        return error.NotFound;
    }

    /// Return the nth live user name. VFS enumeration handles dot entries.
    pub fn entryAt(self: *Volume, dir: u32, index: usize) Error!?Entry {
        var it = try self.cursor(dir, false);
        var n: usize = 0;
        while (try it.next()) |slot| {
            const entry = try slot.decode() orelse continue;
            if (dot(entry.name)) continue;
            if (index == n) return entry;
            n += 1;
        }
        return null;
    }

    /// Locate a surviving directory name after removing a hard link.
    pub fn nameOf(self: *Volume, ino: u32) Error!struct { dir: u32, name: []const u8 } {
        const imap = try self.page(self.imap, false);
        for (root..self.count + 1) |i| {
            const id: u32 = @intCast(i);
            if ((id < first_inode and id != root) or !bit(imap, id - 1)) continue;
            if (try inodeKind(try self.inode(id, false)) != .directory) continue;
            var it = try self.cursor(id, false);
            while (try it.next()) |slot| {
                const entry = try slot.decode() orelse continue;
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

    fn adjustLinks(raw: []u8, add: bool, now: u32) Error!void {
        const links = get(u16, raw, 26);
        if (add and links >= 32000) return error.NoSpace;
        if (!add and links == 0) return error.InvalidVolume;
        put(u16, raw, 26, if (add) links + 1 else links - 1);
        put(u32, raw, 12, now);
    }

    fn insert(self: *Volume, dir: u32, entry: Entry, now: u32) Error!void {
        try valid(entry.name);
        var it = try self.cursor(dir, true);
        const need = mem.alignForward(usize, 8 + entry.name.len, 4);
        var space: ?[]u8 = null;
        var used_prefix: usize = 0;
        while (try it.next()) |slot| {
            const found = try slot.decode();
            if (found) |other| {
                if (mem.eql(u8, other.name, entry.name)) return error.AlreadyExists;
                if (space != null) continue;
                const used = mem.alignForward(usize, 8 + other.name.len, 4);
                if (slot.record.len - used >= need) {
                    space = slot.record;
                    used_prefix = used;
                }
            } else if (space == null and slot.record.len >= need) space = slot.record;
        }
        const dst = space orelse blk: {
            const size = get(u32, it.raw, 4);
            const id = try self.dataBlock(it.raw, size / block_size, true);
            put(u32, it.raw, 4, size + block_size);
            break :blk (try self.page(id, true))[0..];
        };
        // Never shorten an existing record until duplicate detection is complete.
        if (used_prefix != 0) put(u16, dst, 4, @intCast(used_prefix));
        encodeEntry(dst[used_prefix..], entry.ino, entry.kind, entry.name);
        changed(it.raw, now);
        if (entry.kind == .directory) try adjustLinks(it.raw, true, now);
    }

    fn remove(self: *Volume, dir: u32, name: []const u8, now: u32) Error!void {
        try valid(name);
        var it = try self.cursor(dir, true);
        while (try it.next()) |slot| {
            const entry = try slot.decode() orelse continue;
            if (!mem.eql(u8, name, entry.name)) continue;
            if (slot.previous) |prev| put(u16, prev, 4, @intCast(prev.len + slot.record.len));
            put(u32, slot.record, 0, 0);
            changed(it.raw, now);
            if (entry.kind == .directory) try adjustLinks(it.raw, false, now);
            return;
        }
        return error.NotFound;
    }

    /// Allocate a named regular file, directory or link with an owned target.
    pub fn create(self: *Volume, dir: u32, name: []const u8, kind: Kind, mode: u32, target: []const u8, now: u32) Error!u32 {
        try valid(name);
        if (kind == .symlink) {
            if (target.len == 0) return error.NotFound;
            if (target.len >= block_size) return error.NameTooLong;
            if (mem.indexOfScalar(u8, target, 0) != null) return error.InvalidPath;
        }
        const ino = try self.reserve(true);
        const raw = try self.inode(ino, true);
        newInode(raw, kind, mode, now);
        switch (kind) {
            .directory => {
                const first = try self.dataBlock(raw, 0, true);
                dots(try self.page(first, true), ino, dir);
                put(u32, raw, 4, block_size);
                try self.updateDirectories(true);
            },
            .symlink => if (target.len < 60) {
                @memcpy(raw[40..][0..target.len], target);
                put(u32, raw, 4, @intCast(target.len));
            } else try self.writeBytes(raw, 0, target, now),
            .file => {},
        }
        try self.insert(dir, .{ .ino = ino, .kind = kind, .name = name }, now);
        return ino;
    }

    /// A hard link shares the source inode, permissions and data.
    pub fn link(self: *Volume, dir: u32, name: []const u8, ino: u32, now: u32) Error!void {
        const raw = try self.inode(ino, true);
        const kind = try inodeKind(raw);
        if (kind == .directory) return error.PermissionDenied;
        try self.insert(dir, .{ .ino = ino, .kind = kind, .name = name }, now);
        try adjustLinks(raw, true, now);
    }

    /// Remove one name. Callers preserve any open unlinked file in memory.
    pub fn unlink(self: *Volume, dir: u32, name: []const u8, directory: bool, now: u32) Error!void {
        try valid(name);
        const entry = try self.lookup(dir, name);
        if (entry.kind == .directory) {
            if (!directory) return error.IsADirectory;
            if (try self.entryAt(entry.ino, 0) != null) return error.NotEmpty;
        } else if (directory) return error.NotADirectory;
        try self.remove(dir, name, now);
        const raw = try self.inode(entry.ino, true);
        if (directory) {
            try self.updateDirectories(false);
            try adjustLinks(raw, false, now);
        }
        try adjustLinks(raw, false, now);
        if (get(u16, raw, 26) != 0) return;
        if (entry.kind != .symlink or get(u32, raw, 4) >= 60) try self.resize(raw, 0);
        @memset(raw, 0);
        put(u32, raw, 20, now);
        try self.discard(true, entry.ino);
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
        try self.remove(from, old, now);
        try self.insert(to, .{ .ino = src.ino, .kind = src.kind, .name = name }, now);
        put(u32, try self.inode(src.ino, true), 12, now);
        if (src.kind == .directory and from != to) {
            var it = try self.cursor(src.ino, true);
            while (try it.next()) |slot| {
                const entry = try slot.decode() orelse continue;
                if (mem.eql(u8, entry.name, "..")) {
                    put(u32, slot.record, 0, to);
                    return;
                }
            }
            return error.InvalidVolume;
        }
    }

    fn claim(self: *Volume, used: *Block, id: u32) Error!void {
        if (id < self.start or id >= self.blocks or bit(used, id)) return error.InvalidVolume;
        mark(used, id, true);
    }

    fn auditInode(self: *Volume, used: *Block, raw: []u8, kind: Kind) Error!void {
        const size = get(u32, raw, 4);
        if (get(u32, raw, 32) != 0 or get(u32, raw, 104) != 0 or get(u32, raw, 108) != 0 or
            get(u16, raw, 2) != 0 or get(u16, raw, 24) != 0 or get(u32, raw, 120) != 0)
            return error.UnsupportedFormat;
        if (size > max_size or get(u16, raw, 26) == 0) return error.InvalidVolume;
        if (kind == .directory and (size == 0 or size % block_size != 0)) return error.InvalidVolume;
        if (kind == .symlink) {
            if (size == 0 or size >= block_size) return error.InvalidVolume;
            if (size < 60) {
                if (get(u32, raw, 28) != 0 or mem.indexOfScalar(u8, raw[40..][0..size], 0) != null)
                    return error.InvalidVolume;
                return;
            }
        }
        if (get(u32, raw, 92) != 0 or get(u32, raw, 96) != 0) return error.UnsupportedFormat;
        const indirect = get(u32, raw, 88);
        var allocated: u32 = 0;
        if (indirect != 0) {
            try self.claim(used, indirect);
            allocated += sectors;
        }
        const end = (size + block_size - 1) / block_size;
        for (0..if (indirect == 0) @as(usize, 12) else max_size / block_size) |n| {
            const id = try self.dataBlock(raw, @intCast(n), false);
            if (id == 0) {
                if (n < end and kind != .file) return error.InvalidVolume;
                continue;
            }
            if (n >= end) return error.InvalidVolume;
            try self.claim(used, id);
            allocated += sectors;
            if (kind == .symlink and mem.indexOfScalar(u8, (try self.page(id, false))[0..size], 0) != null)
                return error.InvalidVolume;
        }
        if (allocated != get(u32, raw, 28)) return error.InvalidVolume;
    }

    /// Reject malformed references, cycles, unreachable inodes, bitmap
    /// disagreement and unsupported features before accepting any writer.
    pub fn audit(self: *Volume) Error!void {
        const sb = (try self.page(0, false))[1024..];
        const gd = try self.page(1, false);
        const bitmap = try self.page(self.map, false);
        const imap = try self.page(self.imap, false);
        const used = try self.allocator.create(Block);
        defer self.allocator.destroy(used);
        @memset(used, 0);
        for (0..self.start) |n| mark(used, @intCast(n), true);
        const Ref = struct { links: u32 = 0, parent: u32 = 0, up: u32 = 0 };
        const refs = try self.allocator.alloc(Ref, self.count + 1);
        defer self.allocator.free(refs);
        @memset(refs, .{});
        refs[root].parent = root;
        var free_inodes: u32 = 0;
        var dirs: u32 = 0;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        for (1..self.count + 1) |i| {
            const ino: u32 = @intCast(i);
            if (!bit(imap, ino - 1)) {
                if (ino < first_inode) return error.InvalidVolume;
                free_inodes += 1;
                continue;
            }
            if (ino < first_inode and ino != root) continue;
            const raw = try self.inode(ino, false);
            const kind = try inodeKind(raw);
            try self.auditInode(used, raw, kind);
            if (kind != .directory) {
                if (ino == root) return error.InvalidVolume;
                continue;
            }
            dirs += 1;
            names.clearRetainingCapacity();
            var it = try self.cursor(ino, false);
            while (try it.next()) |slot| {
                const entry = try slot.decode() orelse continue;
                if (entry.ino < first_inode and entry.ino != root) return error.InvalidVolume;
                if (try inodeKind(try self.inode(entry.ino, false)) != entry.kind) return error.InvalidVolume;
                if ((try names.getOrPut(self.allocator, entry.name)).found_existing) return error.InvalidVolume;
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
            if ((id < first_inode and id != root) or !bit(imap, id - 1)) continue;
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
        var free_blocks: u32 = 0;
        for (0..self.blocks) |n| {
            const id: u32 = @intCast(n);
            if (bit(used, id) != bit(bitmap, id)) return error.InvalidVolume;
            if (!bit(used, id)) free_blocks += 1;
        }
        if (free_blocks != get(u32, sb, 12) or free_blocks != get(u16, gd, 12) or
            free_inodes != get(u32, sb, 16) or free_inodes != get(u16, gd, 14) or
            dirs != get(u16, gd, 16)) return error.InvalidVolume;
    }
};
