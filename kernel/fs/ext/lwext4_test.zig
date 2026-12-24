//! Host checks for the layer 3 lwext4 adapter using an isolated sector array.
//! Each test owns its disk, serializes edits and remounts persisted bytes.

const std = @import("std");
const t = std.testing;
const block = @import("../../drivers/block/device.zig");
const ext = @import("lwext4.zig");
const root = ext.root;
const journal = @import("../block_journal.zig");
const home_sectors = 256 * 8;

const Disk = struct {
    bytes: []block.Sector,
    fail: bool = false,
    operations: usize = 0,
    stop: ?usize = null,

    fn step(self: *Disk) block.Error!void {
        if (self.fail or self.stop == self.operations) return error.IoError;
        self.operations += 1;
    }

    fn arm(self: *Disk, stop: ?usize) void {
        self.operations = 0;
        self.stop = stop;
    }

    fn protected() !Disk {
        var raw = try init();
        defer raw.deinit();
        var result: Disk = .{ .bytes = try t.allocator.alloc(block.Sector, home_sectors + journal.tail_sectors) };
        errdefer result.deinit();
        @memset(result.bytes, @splat(0));
        @memcpy(result.bytes[0..home_sectors], raw.bytes);
        try journal.Log.initialize(result.device(), 256, @splat(1));
        return result;
    }

    fn init() !Disk {
        var self: Disk = .{ .bytes = try t.allocator.alloc(block.Sector, 256 * 8) };
        errdefer self.deinit();
        @memset(self.bytes, @splat(0));
        try ext.format(self.device(), .ext2, @splat(1));
        return self;
    }

    fn deinit(self: *Disk) void {
        t.allocator.free(self.bytes);
    }

    fn device(self: *Disk) block.Device {
        return .{ .context = self, .sectors = self.bytes.len, .ops = &.{ .read = read, .writer = .{ .write = write, .flush = flush } } };
    }

    fn read(ptr: *anyopaque, n: u64, data: *block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ptr));
        data.* = self.bytes[n];
    }

    fn write(ptr: *anyopaque, n: u64, data: *const block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ptr));
        try self.step();
        self.bytes[n] = data.*;
    }

    fn flush(ptr: *anyopaque) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ptr));
        try self.step();
    }
};

test "ext2 persists sparse indirect writes, hard links, modes, times and both symlink layouts" {
    var disk = try Disk.init();
    defer disk.deinit();
    try t.expect(try ext.present(disk.device()));
    const offset = 15 * ext.block_size - 2;
    const long = "/data/abcdefghijklmnopqrstuvwxyz/ABCDEFGHIJKLMNOPQRSTUVWXYZ/target";
    {
        const v = try ext.Volume.mount(t.allocator, disk.device());
        defer v.deinit();
        const dir = try v.create(root, "d", .directory, 0o755, "", 1);
        const ino = try v.create(dir, "file", .file, 0o640, "", 2);
        try v.write(ino, offset, "abcd", 3);
        try v.link(root, "copy", ino, 4);
        try v.chmod(ino, 0o600, 5);
        try v.setTimes(ino, 41, 42, 43);
        _ = try v.create(dir, "short", .symlink, 0o777, "../copy", 6);
        _ = try v.create(dir, "long", .symlink, 0o777, long, 6);
        try v.audit();
        try v.commit();
    }
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const dir = (try v.lookup(root, "d")).ino;
    const id = (try v.lookup(dir, "file")).ino;
    try t.expectEqual(id, (try v.lookup(root, "copy")).ino);
    const st = try v.stat(id);
    try t.expect(st.links == 2 and st.mode == 0o600 and st.access == 41 and st.modify == 42 and st.change == 43);
    var data: [128]u8 = undefined;
    try t.expectEqual(6, try v.read(id, offset - 2, &data));
    try t.expectEqualStrings("\x00\x00abcd", data[0..6]);
    for ([_][]const u8{ "short", "long" }, [_][]const u8{ "../copy", long }) |name, target| {
        const n = try v.read((try v.lookup(dir, name)).ino, 0, &data);
        try t.expectEqualStrings(target, data[0..n]);
        try v.unlink(dir, name, false, 7);
    }
    try v.unlink(root, "copy", false, 8);
    try t.expectEqual(1, (try v.stat(id)).links);
    try v.truncate(id, offset + 1, 9);
    try v.truncate(id, offset + 4, 10);
    try t.expectEqual(4, try v.read(id, offset, &data));
    try t.expectEqualStrings("a\x00\x00\x00", data[0..4]);
    try v.unlink(dir, "file", false, 11);
    try v.unlink(root, "d", true, 12);
    try v.audit();
    try v.commit();
}

test "ext2 repairs dot-dot, prevents cycles, and rolls back failed replacement" {
    var disk = try Disk.init();
    defer disk.deinit();
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const a = try v.create(root, "a", .directory, 0o755, "", 1);
    const b = try v.create(root, "b", .directory, 0o755, "", 1);
    const c = try v.create(a, "c", .directory, 0o755, "", 1);
    try v.rename(a, "c", b, "new", false, 2);
    try t.expectEqual(b, (try v.lookup(c, "..")).ino);
    try t.expectEqual(2, (try v.stat(a)).links);
    try t.expectEqual(3, (try v.stat(b)).links);
    try t.expectError(error.InvalidPath, v.rename(root, "b", c, "cycle", false, 3));
    try t.expectError(error.NotEmpty, v.rename(root, "a", root, "b", false, 3));
    try t.expectError(error.AlreadyExists, v.rename(root, "b", root, "a", true, 3));
    try t.expectError(error.PermissionDenied, v.link(root, "alias", a, 3));
    try v.commit();
    v.finish();
    const ino = try v.create(a, "temp", .file, 0o600, "", 4);
    const bytes = try t.allocator.alloc(u8, 256 * 4096);
    defer t.allocator.free(bytes);
    @memset(bytes, 'z');
    try t.expectError(error.NoSpace, v.write(ino, 0, bytes, 5));
    v.finish();
    try t.expectError(error.NotFound, v.lookup(a, "temp"));
    try v.audit();
    _ = try v.create(b, "bad", .file, 0o644, "", 6);
    disk.fail = true;
    try t.expectError(error.IoError, v.commit());
    v.finish();
    try t.expectError(error.IoError, v.lookup(root, "a"));
}

test "ext2 refuses unsupported features and inconsistent allocation before writing" {
    var disk = try Disk.init();
    defer disk.deinit();
    // Compression is incompatible even in the full ext4 build.
    disk.bytes[2][96] |= 1;
    try t.expectError(error.UnsupportedFormat, ext.Volume.mount(t.allocator, disk.device()));
    disk.bytes[2][96] &= ~@as(u8, 1);
    disk.bytes[16][4] ^= 16;
    try t.expectError(error.InvalidVolume, ext.Volume.mount(t.allocator, disk.device()));
    disk.bytes[16][4] ^= 16;
    // Locate the root by its dot entries, independently of mkfs layout.
    for (disk.bytes) |*sector| {
        if (sector[0] == 2 and sector[8] == '.' and sector[20] == '.' and sector[21] == '.') {
            sector[4] = 0;
            break;
        }
    } else return error.MissingRoot;
    try t.expectError(error.InvalidVolume, ext.Volume.mount(t.allocator, disk.device()));
}

test "ext2 grows a directory, reuses holes and preserves aliases across a remount" {
    var disk = try Disk.init();
    defer disk.deinit();
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const ino = try v.create(root, "base", .file, 0o644, "", 1);
    var name: [128]u8 = @splat('a');
    for (0..70) |i| {
        name[0] = @intCast('0' + i);
        try v.link(root, &name, ino, 2);
    }
    try t.expectEqual(3 * ext.block_size, (try v.stat(root)).size);
    for (0..70) |i| {
        if (i % 2 != 0) continue;
        name[0] = @intCast('0' + i);
        try v.unlink(root, &name, false, 3);
    }
    name[0] = '1';
    try t.expectError(error.AlreadyExists, v.link(root, &name, ino, 4));
    try v.rename(root, "base", root, &name, false, 5);
    try t.expectEqual(ino, (try v.lookup(root, "base")).ino);
    try t.expectError(error.AlreadyExists, v.rename(root, "base", root, &name, true, 6));
    name[0] = '0';
    try v.link(root, &name, ino, 7);
    try v.audit();
    try v.commit();
    v.finish();
    const fresh = try ext.Volume.mount(t.allocator, disk.device());
    defer fresh.deinit();
    try t.expectEqual(37, (try fresh.stat(ino)).links);
    try t.expectEqual(ino, (try fresh.entryAt(root, 37)).?.ino);
    try t.expect(try fresh.entryAt(root, 38) == null);
    try t.expectEqual(ext.Kind.directory, (try fresh.lookup(root, "lost+found")).kind);
}

test "ext2 bounds sparse files and releases the last indirect allocation" {
    var disk = try Disk.init();
    defer disk.deinit();
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const ino = try v.create(root, "last", .file, 0o600, "", 1);
    try v.write(ino, ext.max_size - 1, "x", 2);
    try t.expectEqual(24, (try v.stat(ino)).sectors_used);
    try t.expectError(error.FileTooLarge, v.write(ino, ext.max_size, "y", 3));
    try t.expectError(error.FileTooLarge, v.truncate(ino, ext.max_size + 1, 3));
    try v.truncate(ino, 1, 4);
    try t.expectEqual(0, (try v.stat(ino)).sectors_used);
    try v.audit();
}

const Edit = enum {
    allocate,
    sparse,
    truncate,
    replace,
    move_directory,
    unlink,
    alias,

    fn stage(edit: Edit, v: *ext.Volume) !void {
        const left = (try v.lookup(root, "left")).ino;
        const right = (try v.lookup(root, "right")).ino;
        const src = (try v.lookup(left, "file")).ino;
        switch (edit) {
            .allocate => {
                const ino = try v.create(left, "created", .file, 0o600, "", 7);
                try v.write(ino, 4094, "across two blocks", 8);
            },
            .sparse => try v.write(src, 2048 * ext.block_size, "new extent", 8),
            .truncate => try v.truncate(src, 3, 8),
            .replace => try v.rename(left, "file", right, "old", false, 8),
            .move_directory => try v.rename(left, "child", right, "moved", false, 8),
            .unlink => try v.unlink(left, "file", false, 8),
            .alias => {
                try v.link(right, "alias", src, 8);
                try v.chmod(src, 0o400, 9);
            },
        }
    }
};

fn prepare(disk: *Disk) !void {
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const left = try v.create(root, "left", .directory, 0o755, "", 1);
    const right = try v.create(root, "right", .directory, 0o700, "", 2);
    _ = try v.create(left, "child", .directory, 0o755, "", 3);
    const src = try v.create(left, "file", .file, 0o644, "", 4);
    const dst = try v.create(right, "old", .file, 0o600, "", 4);
    try v.write(src, 0, "original contents", 5);
    try v.write(src, 12 * ext.block_size, "indirect", 5);
    try v.write(dst, 0, "obsolete", 6);
    try v.commit();
}

fn runEdit(disk: *Disk, edit: Edit, cut: ?usize) !void {
    disk.arm(null);
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    try edit.stage(v);
    disk.arm(cut);
    try v.commit();
}

fn remount(disk: *Disk, cut: ?usize) !void {
    disk.arm(cut);
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    try v.audit();
}

fn sameHome(disk: *Disk, home: []const block.Sector) bool {
    return std.mem.eql(u8, std.mem.sliceAsBytes(home), std.mem.sliceAsBytes(disk.bytes[0..home_sectors]));
}

test "ext2 redo yields exactly the old or new image at every write and flush, including replay" {
    var disk = try Disk.protected();
    defer disk.deinit();
    try prepare(&disk);
    // An empty commit record invalidates all older payloads. Restoring
    // the home region and record is sufficient between independent cuts.
    const initial = try t.allocator.dupe(block.Sector, disk.bytes[0 .. home_sectors + 1]);
    defer t.allocator.free(initial);
    for (std.enums.values(Edit)) |edit| {
        @memcpy(disk.bytes[0..initial.len], initial);
        try runEdit(&disk, edit, null);
        const steps = disk.operations;
        const expected = try t.allocator.dupe(block.Sector, disk.bytes[0..home_sectors]);
        defer t.allocator.free(expected);
        try t.expect(!sameHome(&disk, initial[0..home_sectors]));
        var replayed = false;
        for (0..steps) |cut| {
            @memcpy(disk.bytes[0..initial.len], initial);
            try t.expectError(error.IoError, runEdit(&disk, edit, cut));
            disk.arm(0);
            const report = try ext.Volume.inspect(t.allocator, disk.device());
            try t.expectEqual(0, disk.operations);
            if (report.pending != 0 and !replayed) {
                const pending = try t.allocator.dupe(block.Sector, disk.bytes[0..initial.len]);
                defer t.allocator.free(pending);
                try remount(&disk, null);
                const replay_steps = disk.operations;
                try t.expect(replay_steps > 8);
                for (0..replay_steps) |second| {
                    @memcpy(disk.bytes[0..initial.len], pending);
                    try t.expectError(error.IoError, remount(&disk, second));
                    try remount(&disk, null);
                    try t.expect(sameHome(&disk, expected));
                }
                replayed = true;
            }
            try remount(&disk, null);
            if (report.pending != 0) {
                try t.expect(sameHome(&disk, expected));
            } else {
                try t.expect(sameHome(&disk, initial[0..home_sectors]) or sameHome(&disk, expected));
            }
            try remount(&disk, 0);
            try t.expectEqual(0, disk.operations);
        }
        try t.expect(replayed);
    }
}

test "a detached file keeps sparse pages and rolls back failed cross-page writes" {
    var pages: ext.Detached = .{};
    defer pages.deinit(t.allocator);
    const pos = ext.block_size - 2;
    try pages.write(t.allocator, pos, "ab");
    try pages.write(t.allocator, ext.max_size - 2, "cd");
    try t.expectEqual(16, pages.sectorsUsed());
    var buf: [4]u8 = undefined;
    for (0..3) |i| {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = i });
        const data: [4096 + 3]u8 = @splat(42);
        try t.expectError(error.OutOfMemory, pages.write(failing.allocator(), pos, &data));
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqual(16, pages.sectorsUsed());
        pages.read(pos, &buf);
        try t.expectEqualStrings("ab\x00\x00", &buf);
    }
    try pages.write(t.allocator, pos, "data");
    pages.read(pos, &buf);
    try t.expectEqualStrings("data", &buf);
    pages.shrink(t.allocator, ext.max_size, pos + 1);
    try t.expectEqual(8, pages.sectorsUsed());
    pages.read(pos, &buf);
    try t.expectEqualStrings("d\x00\x00\x00", &buf);
    pages.read(ext.max_size - 4, &buf);
    try t.expectEqualStrings("\x00\x00\x00\x00", &buf);
}

fn resident(v: *ext.Volume) usize {
    return v.memory.?.pages.blocks.count();
}

test "volatile ext2 starts empty, reclaims sparse payload and mapping blocks and resets at boot" {
    const v = try ext.Volume.temporary(t.allocator);
    defer v.deinit();
    try t.expectEqual(ext.Family.ext2, v.family);
    try t.expectEqual(4096, v.count);
    try t.expectEqual(0o777, (try v.stat(root)).mode);
    try t.expect(try v.entryAt(root, 0) == null);
    try t.expect(!v.log.protected);
    try t.expectError(error.IoError, v.disk.write(0, &@as(block.Sector, @splat(0))));

    const sock = try v.create(root, "channel", .socket, 0o630, "", 1);
    const file = try v.create(root, "file", .file, 0o600, "", 2);
    try v.commit();
    v.finish();
    const base = resident(v);
    try t.expect(base < 32);
    const offset = ext.max_size - 1;
    try v.write(file, offset, "Z", 3);
    try v.commit();
    v.finish();
    try t.expectEqual(base + 3, resident(v));
    var bytes: [4]u8 = undefined;
    try t.expectEqual(4, try v.read(file, offset - 3, &bytes));
    try t.expectEqualStrings("\x00\x00\x00Z", &bytes);
    try v.truncate(file, 0, 4);
    try v.commit();
    v.finish();
    try t.expectEqual(base, resident(v));

    try t.expectEqual(ext.Kind.socket, (try v.stat(sock)).kind);
    try t.expectEqual(0o630, (try v.stat(sock)).mode);
    try v.unlink(root, "channel", false, 5);
    try v.write(file, 0, "secret", 6);
    try v.commit();
    v.finish();
    try t.expectEqual(base + 1, resident(v));
    try v.unlink(root, "file", false, 7);
    try v.commit();
    v.finish();
    try t.expectEqual(base, resident(v));
    try v.audit();
    _ = try v.create(root, "boot", .file, 0o600, "", 8);
    try v.commit();
    v.finish();

    const other = try ext.Volume.temporary(t.allocator);
    defer other.deinit();
    try t.expectError(error.NotFound, other.lookup(root, "boot"));
    try t.expectEqual(ext.Kind.file, (try v.lookup(root, "boot")).kind);
}

test "volatile publication rolls back partial reservations and can retry after memory pressure" {
    const v = try ext.Volume.temporary(t.allocator);
    defer v.deinit();
    const id = try v.create(root, "saved", .file, 0o600, "", 1);
    try v.write(id, 0, "old", 1);
    try v.commit();
    v.finish();
    const base = resident(v);

    try v.memory.?.pages.blocks.ensureUnusedCapacity(t.allocator, 4);
    // Fault only the volatile store. lwext4 can still stage all data
    // and metadata, exercising allocation failures during publication.
    for (0..4) |i| {
        try v.write(id, 0, "new", 2);
        try v.write(id, 8192 * ext.block_size, "Z", 3);
        try v.chmod(id, 0o755, 4);
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = i });
        {
            v.memory.?.allocator = failing.allocator();
            defer v.memory.?.allocator = t.allocator;
            try t.expectError(error.OutOfMemory, v.commit());
        }
        v.finish();
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqual(base, resident(v));
        try t.expect(!v.failed);
        try t.expectEqual(0o600, (try v.stat(id)).mode);
        try t.expectEqual(3, (try v.stat(id)).size);
        var bytes: [3]u8 = undefined;
        try t.expectEqual(3, try v.read(id, 0, &bytes));
        try t.expectEqualStrings("old", &bytes);
        try v.audit();
        v.finish();
    }
    try v.write(id, 8192 * ext.block_size, "Z", 5);
    try v.commit();
    v.finish();
    try t.expectEqual(base + 3, resident(v));
    try v.audit();
}

test "volatile mount releases its unpublished state if the formatter runs out of RAM" {
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    try t.expectError(error.OutOfMemory, ext.Volume.temporary(failing.allocator()));
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

test "ext2 checks redo payloads, addresses, header and identity before modifying home sectors" {
    var disk = try Disk.protected();
    defer disk.deinit();
    try prepare(&disk);
    const before = try t.allocator.dupe(block.Sector, disk.bytes[0..home_sectors]);
    defer t.allocator.free(before);
    var n: usize = 0;
    while (n < 512) : (n += 1) {
        try t.expectError(error.IoError, runEdit(&disk, .allocate, n));
        if (disk.bytes[home_sectors][28] != 0) break;
    }
    try t.expect(n < 512);
    for ([_]usize{ home_sectors, home_sectors + 1, home_sectors + 16, 2 }, [_]usize{ 32, 0, 43, 104 }) |sector, byte| {
        disk.bytes[sector][byte] ^= 1;
        try t.expectError(error.InvalidVolume, remount(&disk, 0));
        try t.expectEqual(0, disk.operations);
        disk.bytes[sector][byte] ^= 1;
        try t.expect(sameHome(&disk, before));
    }
    var output = try Disk.init();
    defer output.deinit();
    var buf: journal.Block = undefined;
    try ext.Volume.copyTo(t.allocator, disk.device(), output.device(), &buf);
    try t.expect(sameHome(&disk, before));
    try remount(&output, 0);
    try remount(&disk, null);
    try t.expect(sameHome(&disk, output.bytes));
}

test "legacy ext2 dirty state prevents mounting partial home writes" {
    var disk = try Disk.init();
    defer disk.deinit();
    try prepare(&disk);
    const old = try t.allocator.dupe(block.Sector, disk.bytes);
    defer t.allocator.free(old);
    try runEdit(&disk, .replace, null);
    const steps = disk.operations;
    const expected = try t.allocator.dupe(block.Sector, disk.bytes);
    defer t.allocator.free(expected);
    for (0..steps) |cut| {
        @memcpy(disk.bytes, old);
        try t.expectError(error.IoError, runEdit(&disk, .replace, cut));
        if (disk.bytes[2][58] == 0) {
            try t.expectError(error.InvalidVolume, remount(&disk, 0));
        } else {
            try remount(&disk, 0);
            try t.expect(sameHome(&disk, old) or sameHome(&disk, expected));
        }
    }
}

test "ext2 preserves boundary data while shrinking across double indirect tables" {
    var disk = try Disk.protected();
    defer disk.deinit();
    const boundary = (12 + 1024) * ext.block_size;
    const next = boundary + 1024 * ext.block_size;
    const id = blk: {
        const v = try ext.Volume.mount(t.allocator, disk.device());
        defer v.deinit();
        const id = try v.create(root, "large", .file, 0o600, "", 1);
        try v.write(id, boundary - 2, "abcd", 2);
        try v.write(id, next - 2, "efgh", 3);
        try t.expectEqual(8 * 8, (try v.stat(id)).sectors_used);
        try v.commit();
        break :blk id;
    };
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    var buf: [4]u8 = undefined;
    try t.expectEqual(4, try v.read(id, next - 2, &buf));
    try t.expectEqualStrings("efgh", &buf);
    try v.truncate(id, next, 4);
    try t.expectEqual(6 * 8, (try v.stat(id)).sectors_used);
    try v.truncate(id, boundary + 1, 5);
    try t.expectEqual(5 * 8, (try v.stat(id)).sectors_used);
    try v.truncate(id, boundary + 5, 6);
    try t.expectEqual(4, try v.read(id, boundary - 2, &buf));
    try t.expectEqualStrings("abc\x00", &buf);
    try v.truncate(id, boundary, 7);
    try t.expectEqual(2 * 8, (try v.stat(id)).sectors_used);
    try v.truncate(id, 0, 8);
    try t.expectEqual(0, (try v.stat(id)).sectors_used);
    try v.audit();
}

test "lwext4 selects ext3 and ext4 explicitly and the lean build rejects extents" {
    for ([_]ext.Family{ .ext3, .ext4 }) |family| {
        var disk = try @import("../../drivers/block/memory.zig").init(t.allocator, 12 * 1024 * 1024);
        defer disk.deinit();
        if (family == .ext4 and !ext.hasExt4()) {
            try t.expectError(error.UnsupportedFormat, ext.format(disk.device(), family, @splat(2)));
            try t.expect(!try ext.present(disk.device()));
            try ext.format(disk.device(), .ext3, @splat(2));
            disk.data[2][96] |= 0x40;
            try t.expectError(error.UnsupportedFormat, ext.Volume.inspect(t.allocator, disk.device()));
            continue;
        }
        try ext.format(disk.device(), family, @splat(2));
        const report = try ext.Volume.inspect(t.allocator, disk.device());
        try t.expectEqual(family, report.family);
        {
            const v = try ext.Volume.mount(t.allocator, disk.device());
            defer v.deinit();
            const id = try v.create(root, "data", .file, 0o640, "", 1);
            try v.write(id, 0, "test", 2);
            try v.write(id, 1025 * ext.block_size, "tail", 3);
            try v.link(root, "another", id, 4);
            try v.unlink(root, "data", false, 5);
            try v.commit();
        }
        const v = try ext.Volume.mount(t.allocator, disk.device());
        defer v.deinit();
        const id = (try v.lookup(root, "another")).ino;
        var buf: [8]u8 = undefined;
        try t.expectEqual(8, try v.read(id, 1025 * ext.block_size - 4, &buf));
        try t.expectEqualStrings("\x00\x00\x00\x00tail", &buf);
        var preserved = try v.preserve(id);
        defer preserved.deinit(t.allocator);
        try t.expectEqual(16, preserved.sectorsUsed());
        @memset(&buf, 1);
        preserved.read(1025 * ext.block_size - 4, &buf);
        try t.expectEqualStrings("\x00\x00\x00\x00tail", &buf);
        try v.truncate(id, 2, 6);
        try v.commit();
        try v.audit();
    }
}
