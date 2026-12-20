//! Host tests for Layer 3 FAT32. A private in-memory disk backs the
//! metadata and the first data sectors, with explicit failure injection.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const block = @import("../../drivers/block/device.zig");
const fat = @import("fat32.zig");
const Volume = fat.Volume;
const Sector = block.Sector;

const fat_start = 32;
const fat_len = 512;
const root = fat_start + 2 * fat_len;
const total = root + 65_525;

const Disk = struct {
    bytes: []Sector,
    fail_flush: bool = false,
    writes: usize = 0,

    fn init() !Disk {
        const sectors = try testing.allocator.alloc(Sector, root + 160);
        @memset(sectors, @splat(0));
        const bpb = &sectors[0];
        mem.writeInt(u16, bpb[11..13], 512, .little);
        bpb[13] = 1;
        bpb[14] = fat_start;
        bpb[16] = 2;
        mem.writeInt(u32, bpb[32..36], total, .little);
        mem.writeInt(u32, bpb[36..40], fat_len, .little);
        bpb[44] = 2;
        @memcpy(bpb[71..90], "CATER DATA FAT32   ");
        @memcpy(bpb[510..], "\x55\xaa");
        var disk = Disk{ .bytes = sectors };
        disk.setLink(0, 0x0fff_fff8);
        disk.setLink(1, 0x0fff_ffff);
        for (2..9) |c| disk.setLink(c, @intCast(c + 1));
        disk.setLink(9, 0x0fff_ffff);
        return disk;
    }

    fn setLink(self: *Disk, c: usize, value: u32) void {
        for (0..2) |i| {
            mem.writeInt(u32, self.bytes[fat_start + i * fat_len][c * 4 ..][0..4], value, .little);
        }
    }

    fn device(self: *Disk) block.Device {
        return .{ .context = self, .sectors = total, .ops = &.{ .read = read, .write = write, .flush = flush } };
    }

    fn read(ctx: *anyopaque, lba: u64, dst: *Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        dst.* = self.bytes[lba];
    }

    fn write(ctx: *anyopaque, lba: u64, src: *const Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        self.bytes[lba] = src.*;
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        if (self.fail_flush) return error.IoError;
    }
};

test "block access checks capacity and FAT32 rejects bad geometry or mismatched copies without writes" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    var buf: Sector = undefined;
    try testing.expectError(error.IoError, device.read(total, &buf));
    try testing.expectError(error.IoError, device.write(std.math.maxInt(u64), &buf));
    disk.bytes[0][13] = 0;
    try testing.expectError(error.NotSupported, Volume.mount(testing.allocator, device));
    disk.bytes[0][13] = 1;
    disk.bytes[fat_start][5] ^= 1;
    try testing.expectError(error.IoError, Volume.mount(testing.allocator, device));
    try testing.expectEqual(0, disk.writes);
}

test "FAT32 rejects cycles, cross-linked files and out-of-range clusters on mount" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        _ = try vol.write(try vol.create("a"), 512, "X");
        _ = try vol.write(try vol.create("b"), 0, "Y");
    }
    const writes = disk.writes;
    for ([_]u32{ 10, 12, 0x0fff_fff7, 2, 0 }) |bad| {
        disk.setLink(10, bad);
        try testing.expectError(error.IoError, Volume.mount(testing.allocator, device));
    }
    try testing.expectEqual(writes, disk.writes);
}

test "FAT32 reuses freed clusters, preserves partial writes, and zeroes gaps across FAT sectors" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        const a = try vol.create("A.bin");
        const b = try vol.create("b");
        _ = try vol.write(a, 0, "abcdef");
        _ = try vol.write(b, 0, "old secret");
        _ = try vol.write(a, 510, "123456");
        _ = try vol.write(a, 512, "XY");
        try vol.clear(b, true);
        try testing.expectError(error.NotFound, vol.lookup("b"));
        const reuse = try vol.create("reuse");
        _ = try vol.write(reuse, 120 * 512, "end");
        try testing.expectError(error.NoSpace, vol.write(a, std.math.maxInt(u64), "x"));
        try testing.expectError(error.NoSpace, vol.write(a, total * 512, "x"));
        try testing.expectEqual(516, vol.size(a));
    }
    const restored = try Volume.mount(testing.allocator, device);
    defer restored.deinit();
    const a = try restored.lookup("a.BIN");
    var buf: [520]u8 = undefined;
    try testing.expectEqual(516, try restored.read(a, 0, &buf));
    try testing.expectEqualStrings("abcdef", buf[0..6]);
    try testing.expect(mem.allEqual(u8, buf[6..510], 0));
    try testing.expectEqualStrings("12XY56", buf[510..516]);
    const reuse = try restored.lookup("reuse");
    try testing.expectEqual(520, try restored.read(reuse, 0, &buf));
    try testing.expect(mem.allEqual(u8, &buf, 0));
    try testing.expectEqual(3, try restored.read(reuse, 120 * 512, &buf));
    try testing.expectEqualStrings("end", buf[0..3]);
    const free = restored.free;
    try restored.clear(reuse, false);
    try testing.expectEqual(free + 121, restored.free);
    try testing.expectEqual(0, try restored.read(reuse, 0, &buf));
}

test "FAT32 enforces 8.3 names and directory capacity and stops on flush failure" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    try testing.expectError(error.InvalidPath, vol.create("a..b"));
    try testing.expectError(error.NameTooLong, vol.create("very_long.txt"));
    for (0..fat.slots) |i| {
        var buf: [12]u8 = undefined;
        _ = try vol.create(try std.fmt.bufPrint(&buf, "file{d}", .{i}));
    }
    try testing.expectError(error.AlreadyExists, vol.create("FILE0"));
    try testing.expectError(error.NoSpace, vol.create("more"));
    disk.fail_flush = true;
    try testing.expectError(error.IoError, vol.write(0, 0, "X"));
    const writes = disk.writes;
    try testing.expectError(error.IoError, vol.clear(0, true));
    try testing.expectEqual(writes, disk.writes);
}
