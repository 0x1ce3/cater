//! Host checks for the layer 3 ext2 codec using an isolated sector array.
//! Each test owns its disk, serializes edits and remounts persisted bytes.

const std = @import("std");
const t = std.testing;
const block = @import("../../drivers/block/device.zig");
const ext = @import("ext2.zig");
const root = ext.root;

const Disk = struct {
    bytes: []block.Sector,
    fail: bool = false,

    fn init() !Disk {
        var self: Disk = .{ .bytes = try t.allocator.alloc(block.Sector, 256 * 8) };
        errdefer self.deinit();
        @memset(self.bytes, @splat(0));
        var scratch: [4096]u8 = undefined;
        try ext.format(self.device(), &scratch, @splat(1));
        return self;
    }

    fn deinit(self: *Disk) void {
        t.allocator.free(self.bytes);
    }

    fn device(self: *Disk) block.Device {
        return .{ .context = self, .sectors = self.bytes.len, .ops = &.{ .read = read, .write = write, .flush = flush } };
    }

    fn read(ptr: *anyopaque, n: u64, data: *block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ptr));
        data.* = self.bytes[n];
    }

    fn write(ptr: *anyopaque, n: u64, data: *const block.Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ptr));
        if (self.fail) return error.IoError;
        self.bytes[n] = data.*;
    }

    fn flush(_: *anyopaque) block.Error!void {}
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
    disk.bytes[2][96] |= 0x40;
    try t.expectError(error.UnsupportedFormat, ext.Volume.mount(t.allocator, disk.device()));
    disk.bytes[2][96] = 2;
    disk.bytes[16][4] ^= 16;
    try t.expectError(error.InvalidVolume, ext.Volume.mount(t.allocator, disk.device()));
    disk.bytes[16][4] ^= 16;
    disk.bytes[36 * 8][4] = 0;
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
    try t.expectEqual(ino, (try fresh.entryAt(root, 36)).?.ino);
    try t.expect(try fresh.entryAt(root, 37) == null);
}

test "ext2 bounds sparse files and releases the last indirect allocation" {
    var disk = try Disk.init();
    defer disk.deinit();
    const v = try ext.Volume.mount(t.allocator, disk.device());
    defer v.deinit();
    const ino = try v.create(root, "last", .file, 0o600, "", 1);
    try v.write(ino, ext.max_size - 1, "x", 2);
    try t.expectEqual(16, (try v.stat(ino)).sectors_used);
    try t.expectError(error.FileTooLarge, v.write(ino, ext.max_size, "y", 3));
    try t.expectError(error.FileTooLarge, v.truncate(ino, ext.max_size + 1, 3));
    try v.truncate(ino, 1, 4);
    try t.expectEqual(0, (try v.stat(ino)).sectors_used);
    try v.audit();
}
