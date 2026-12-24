//! Layer 3 read-only filesystem adapter. One mount mutex protects each
//! reader. The C libraries own opaque cursors, never VFS nodes or names.
//! A volume retains its discovered directories until the last vnode closes.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const vnode = @import("../vfs/vnode.zig");
const Allocator = std.mem.Allocator;
const Error = vnode.VfsError;
const Reader = @This();

/// Supported media signatures. The lean profile omits the NTFS library.
pub const Family = enum { iso9660, ntfs };

/// Check signatures before handing a disk to either parser. The EFI boot
/// disk also advertises read-only access and must remain unmounted.
pub fn detect(disk: block.Device) Error!?Family {
    if (!disk.readOnly() or disk.sectors == 0) return null;
    var bytes: block.Sector = undefined;
    try disk.read(0, &bytes);
    if (std.mem.eql(u8, bytes[3..11], "NTFS    ")) return .ntfs;
    if (disk.sectors <= 64) return null;
    try disk.read(64, &bytes);
    if (std.mem.eql(u8, bytes[1..6], "CD001")) return .iso9660;
    return null;
}

const Item = extern struct {
    key: u64,
    length: u64,
};

const Ops = extern struct {
    open: *const fn (*Reader, u64, *Item) callconv(.c) ?*anyopaque,
    close: *const fn (*anyopaque) callconv(.c) void,
    list: *const fn (*anyopaque, *const Item, *Scan) callconv(.c) bool,
    read: *const fn (*anyopaque, *const Item, u64, [*]u8, usize) callconv(.c) bool,
};

extern fn cater_media_reader(ntfs: bool) ?*const Ops;

/// Names, parent links and file identity are stable once a scan succeeds.
pub const Record = struct {
    item: Item,
    kind: vnode.NodeKind,
    name: []const u8,
    parent: ?*Record,
    ino: u64,
    children: ?[]Record = null,

    /// Directories have no readable byte stream in the VFS.
    pub fn size(self: *const Record) u64 {
        return if (self.kind == .file) self.item.length else 0;
    }
};

// A flat ownership list keeps unmount and failure cleanup off the call stack.
const Directory = struct {
    entries: []Record,
    next: ?*Directory,
};

const Scan = struct {
    allocator: Allocator,
    parent: *Record,
    entries: std.ArrayList(Record) = .empty,
    failure: ?Error = null,
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn add(self: *Scan, key: u64, length: u64, directory: bool, name: []const u8) Error!void {
        if (name.len > 128) return error.NameTooLong;
        if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\x00") != null or
            std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
            !std.unicode.utf8ValidateSlice(name)) return error.IoError;
        if (directory) {
            var ancestor: ?*Record = self.parent;
            while (ancestor) |node| : (ancestor = node.parent) {
                if (node.item.key == key) return error.LinkLoop;
            }
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        if ((try self.names.getOrPut(self.allocator, owned)).found_existing) return error.IoError;
        try self.entries.append(self.allocator, .{
            .item = .{ .key = key, .length = length },
            .kind = if (directory) .directory else .file,
            .parent = self.parent,
            .name = owned,
            .ino = vnode.allocIno(),
        });
    }
};

export fn cater_media_add(scan: *Scan, key: u64, length: u64, directory: bool, name: [*]const u8, n: usize) bool {
    if (scan.failure != null) return false;
    scan.add(key, length, directory, name[0..n]) catch |err| {
        scan.failure = err;
        return false;
    };
    return true;
}

export fn cater_media_bytes(self: *Reader, offset: u64, data: [*]u8, count: usize) bool {
    const sector_size = @sizeOf(block.Sector);
    const capacity = self.disk.sectors * sector_size;
    if (offset > capacity or count > capacity - offset) return false;
    var pos: usize = 0;
    while (pos < count) {
        const lba = (offset + pos) / sector_size;
        const start = (offset + pos) % sector_size;
        const n = @min(sector_size - start, count - pos);
        if (self.cached != lba) {
            self.cached = null;
            self.disk.read(lba, &self.sector) catch return false;
            self.cached = lba;
        }
        @memcpy(data[pos..][0..n], self.sector[start..][0..n]);
        pos += n;
    }
    return true;
}

// The NTFS library has process-wide encoding and errno state. Reserve the
// instance for its complete lifetime, including mount and unmount.
var ntfs_active: std.atomic.Value(bool) = .init(false);

disk: block.Device,
allocator: Allocator,
ops: *const Ops,
handle: *anyopaque,
family: Family,
root: Record,
directories: ?*Directory = null,
cached: ?u64 = null,
sector: block.Sector = undefined,

/// Reserve a single read-only device and verify the root before publication.
pub fn open(allocator: Allocator, disk: block.Device, family: Family) Error!*Reader {
    if (!disk.readOnly() or disk.sectors > std.math.maxInt(u64) / 512) return error.InvalidPath;
    const ops = cater_media_reader(family == .ntfs) orelse return error.NotSupported;
    const self = try allocator.create(Reader);
    errdefer allocator.destroy(self);
    if (family == .ntfs and ntfs_active.swap(true, .acq_rel)) return error.Busy;
    errdefer if (family == .ntfs) ntfs_active.store(false, .release);
    self.* = .{
        .disk = disk,
        .allocator = allocator,
        .ops = ops,
        .family = family,
        .handle = undefined,
        .root = .{ .item = undefined, .kind = .directory, .name = "", .parent = null, .ino = vnode.allocIno() },
    };
    self.handle = ops.open(self, disk.sectors * 512, &self.root.item) orelse return error.IoError;
    errdefer ops.close(self.handle);
    _ = try self.children(&self.root);
    return self;
}

/// Close only after the last VFS reference has gone away.
pub fn close(self: *Reader) void {
    while (self.directories) |dir| {
        self.directories = dir.next;
        for (dir.entries) |record| self.allocator.free(record.name);
        self.allocator.free(dir.entries);
        self.allocator.destroy(dir);
    }
    self.ops.close(self.handle);
    if (self.family == .ntfs) ntfs_active.store(false, .release);
    self.allocator.destroy(self);
}

/// Publish a complete immutable directory or discard every partial entry.
pub fn children(self: *Reader, parent: *Record) Error![]Record {
    if (parent.kind != .directory) return error.NotADirectory;
    if (parent.children) |entries| return entries;
    const dir = try self.allocator.create(Directory);
    errdefer self.allocator.destroy(dir);
    var scan: Scan = .{ .allocator = self.allocator, .parent = parent };
    defer scan.entries.deinit(self.allocator);
    defer scan.names.deinit(self.allocator);
    errdefer for (scan.entries.items) |record| self.allocator.free(record.name);
    const ok = self.ops.list(self.handle, &parent.item, &scan);
    if (scan.failure) |err| return err;
    if (!ok) return error.IoError;
    dir.* = .{ .entries = try scan.entries.toOwnedSlice(self.allocator), .next = self.directories };
    self.directories = dir;
    parent.children = dir.entries;
    return dir.entries;
}

/// Always prefer the spelling on disk over a case-insensitive match.
pub fn lookup(self: *Reader, dir: *Record, name: []const u8) Error!*Record {
    const entries = try self.children(dir);
    var folded: ?*Record = null;
    for (entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
        if (folded == null and std.ascii.eqlIgnoreCase(entry.name, name)) folded = entry;
    }
    return folded orelse error.NotFound;
}

/// Read exactly the available prefix. Short library reads signal I/O failure.
pub fn read(self: *Reader, record: *const Record, offset: u64, data: []u8) Error!usize {
    if (record.kind != .file) return error.IsADirectory;
    const n = @min(data.len, record.size() -| offset);
    if (n == 0) return 0;
    if (!self.ops.read(self.handle, &record.item, offset, data.ptr, n)) return error.IoError;
    return n;
}

const Sample = struct {
    data: [22 * 2048]u8 = @splat(0),
    reads: usize = 0,
    fail: ?u64 = null,

    fn sector(context: *anyopaque, lba: u64, out: *block.Sector) block.Error!void {
        const sample: *Sample = @ptrCast(@alignCast(context));
        sample.reads += 1;
        if (sample.fail == lba) return error.IoError;
        out.* = sample.data[lba * 512 ..][0..512].*;
    }

    fn noWrite(_: *anyopaque, _: u64, _: *const block.Sector) block.Error!void {
        unreachable;
    }

    fn noFlush(_: *anyopaque) block.Error!void {
        unreachable;
    }

    fn device(self: *Sample) block.Device {
        return .{ .context = self, .sectors = self.data.len / 512, .ops = &.{ .read = sector } };
    }

    fn iso(self: *Sample) void {
        // Place a boot record before the primary descriptor and use a file
        // whose final two bytes lie in the next logical block.
        @memcpy(self.data[16 * 2048 ..][0..7], "\x00CD001\x01");
        const primary = self.data[17 * 2048 ..];
        @memcpy(primary[0..7], "\x01CD001\x01");
        primary[80] = 22;
        primary[129] = 8;
        primary[156] = 34;
        primary[158] = 18;
        primary[167] = 8;
        primary[181] = 2;
        const entry = self.data[18 * 2048 ..];
        entry[0] = 44;
        entry[2] = 19;
        entry[10] = 2;
        entry[11] = 8;
        entry[32] = 11;
        @memcpy(entry[33..44], "HELLO.TXT;1");
        @memcpy(self.data[20 * 2048 - 2 ..][0..4], "test");
    }
};

test "read-only ISO media skips boot records, caches names and reads across sectors" {
    const t = std.testing;
    var sample: Sample = .{};
    sample.iso();
    const disk = sample.device();
    try t.expectEqual(Family.iso9660, (try detect(disk)).?);
    try t.expectError(error.IoError, disk.write(0, &@as(block.Sector, @splat(0))));
    try disk.flush();
    const reader = try open(t.allocator, disk, .iso9660);
    defer reader.close();
    const count = sample.reads;
    const file = try reader.lookup(&reader.root, "hello.txt");
    try t.expectEqualStrings("HELLO.TXT", file.name);
    try t.expectEqual(count, sample.reads);
    try t.expectEqual(2050, file.size());
    var buf: [12]u8 = undefined;
    try t.expectEqual(4, try reader.read(file, 2046, &buf));
    try t.expectEqualStrings("test", buf[0..4]);
    try t.expectEqual(0, try reader.read(file, 2050, &buf));
    try t.expectEqual(0, try reader.read(file, std.math.maxInt(u64), &buf));
    try t.expectError(error.IsADirectory, reader.read(&reader.root, 0, &buf));
    sample.fail = 19 * 4;
    try t.expectError(error.IoError, reader.read(file, 0, &buf));
    sample.fail = null;
    try t.expectEqual(12, try reader.read(file, 0, &buf));
}

test "media rejects partial directories, invalid extents, missing descriptors and writable disks" {
    const t = std.testing;
    var sample: Sample = .{};
    sample.iso();
    var disk = sample.device();
    disk.ops = &.{ .read = Sample.sector, .writer = .{ .write = Sample.noWrite, .flush = Sample.noFlush } };
    try t.expectEqual(null, try detect(disk));
    try t.expectError(error.InvalidPath, open(t.allocator, disk, .iso9660));
    try t.expectEqual(0, sample.reads);
    disk = sample.device();
    const dir = sample.data[18 * 2048 ..];
    @memcpy(dir[44..88], dir[0..44]);
    try t.expectError(error.IoError, open(t.allocator, disk, .iso9660));
    dir[44] = 0;
    dir[2] = 21;
    try t.expectError(error.IoError, open(t.allocator, disk, .iso9660));
    dir[2] = 18;
    dir[25] = 2;
    try t.expectError(error.LinkLoop, open(t.allocator, disk, .iso9660));
    dir[0] = 0;
    try t.expectError(error.IoError, open(t.allocator, disk, .iso9660));
    sample.data[17 * 2048] = 0;
    try t.expectError(error.IoError, open(t.allocator, disk, .iso9660));
}

test "bad NTFS signatures cannot retain the exclusive mount reservation" {
    const t = std.testing;
    var sample: Sample = .{};
    @memcpy(sample.data[3..11], "NTFS    ");
    const disk = sample.device();
    try t.expectEqual(Family.ntfs, (try detect(disk)).?);
    const failure = if (cater_media_reader(true) == null) error.NotSupported else error.IoError;
    for (0..2) |_| try t.expectError(failure, open(t.allocator, disk, .ntfs));
}
