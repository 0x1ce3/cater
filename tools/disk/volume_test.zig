//! Host tests for Layer 3 FAT32. A private in-memory disk backs the
//! metadata and the first data sectors, with explicit failure injection.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const block = @import("disk_formats").block;
const fat = @import("disk_formats").volume;
const Volume = fat.Volume;
const audit = @import("disk_formats").audit;
const Sector = block.Sector;

const fat_start = 32;
const fat_len = 512;
const root = fat_start + 2 * fat_len;
const total = root + 65_528;
// Only the first few clusters and log pages are touched by these tests.
const tail = root + 168;
const disk_size = total + audit.tail_sectors;
fn position(sector: u64) usize {
    return if (sector >= total) tail + sector - total else sector;
}

const Disk = struct {
    bytes: []Sector,
    fail_flush: bool = false,
    writes: usize = 0,
    remaining: ?usize = null,

    fn step(self: *Disk) block.Error!void {
        if (self.remaining) |n| {
            if (n == 0) return error.IoError;
            self.remaining = n - 1;
        }
    }

    fn init() !Disk {
        const sectors = try testing.allocator.alloc(Sector, tail + 232);
        @memset(sectors, @splat(0));
        const bpb = &sectors[0];
        bpb[0] = 0xeb;
        bpb[2] = 0x90;
        bpb[21] = 0xf8;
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
        try @import("disk_formats").storage.protect(disk.device());
        disk.writes = 0;
        return disk;
    }

    fn setLink(self: *Disk, c: usize, value: u32) void {
        for (0..2) |i| {
            mem.writeInt(u32, self.bytes[fat_start + i * fat_len][c * 4 ..][0..4], value, .little);
        }
    }

    fn device(self: *Disk) block.Device {
        return .{ .context = self, .sectors = disk_size, .ops = &.{ .read = read, .writer = .{ .write = write, .flush = flush } } };
    }

    fn read(ctx: *anyopaque, lba: u64, dst: *Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        dst.* = self.bytes[position(lba)];
    }

    fn write(ctx: *anyopaque, lba: u64, src: *const Sector) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.step();
        self.writes += 1;
        self.bytes[position(lba)] = src.*;
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const self: *Disk = @ptrCast(@alignCast(ctx));
        try self.step();
        if (self.fail_flush) return error.IoError;
    }
};

test "block access checks capacity and FAT32 rejects bad geometry or mismatched copies without writes" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    var buf: Sector = undefined;
    try testing.expectError(error.IoError, device.read(disk_size, &buf));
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
        _ = try vol.write(try vol.create(vol.root, "a", false), 512, "X");
        _ = try vol.write(try vol.create(vol.root, "b", false), 0, "Y");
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
        const a = try vol.create(vol.root, "A.bin", false);
        const b = try vol.create(vol.root, "b", false);
        _ = try vol.write(a, 0, "abcdef");
        _ = try vol.write(b, 0, "old secret");
        _ = try vol.write(a, 510, "123456");
        _ = try vol.write(a, 512, "XY");
        try vol.unlink(vol.root, "b", false);
        try testing.expectError(error.NotFound, vol.lookup(vol.root, "b"));
        const reuse = try vol.create(vol.root, "reuse", false);
        _ = try vol.write(reuse, 120 * 512, "end");
        try testing.expectError(error.NoSpace, vol.write(a, std.math.maxInt(u64), "x"));
        try testing.expectError(error.NoSpace, vol.write(a, total * 512, "x"));
        try testing.expectEqual(516, a.size());
    }
    const restored = try Volume.mount(testing.allocator, device);
    defer restored.deinit();
    const a = try restored.lookup(restored.root, "a.BIN");
    var buf: [520]u8 = undefined;
    try testing.expectEqual(516, try restored.read(a, 0, &buf));
    try testing.expectEqualStrings("abcdef", buf[0..6]);
    try testing.expect(mem.allEqual(u8, buf[6..510], 0));
    try testing.expectEqualStrings("12XY56", buf[510..516]);
    const reuse = try restored.lookup(restored.root, "reuse");
    try testing.expectEqual(520, try restored.read(reuse, 0, &buf));
    try testing.expect(mem.allEqual(u8, &buf, 0));
    try testing.expectEqual(3, try restored.read(reuse, 120 * 512, &buf));
    try testing.expectEqualStrings("end", buf[0..3]);
    const free = restored.free;
    try restored.truncate(reuse);
    try testing.expectEqual(free + 121, restored.free);
    try testing.expectEqual(0, try restored.read(reuse, 0, &buf));
}

test "FAT32 grows the root, checks space before mutation and stops on flush failure" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    try testing.expectError(error.InvalidPath, vol.create(vol.root, "a?b", false));
    try testing.expectError(error.NameTooLong, vol.create(vol.root, &@as([129]u8, @splat('a')), false));
    for (0..128) |i| {
        var buf: [12]u8 = undefined;
        _ = try vol.create(vol.root, try std.fmt.bufPrint(&buf, "file{d}", .{i}), false);
    }
    try testing.expectError(error.AlreadyExists, vol.create(vol.root, "FILE0", false));
    const free = vol.free;
    vol.free = 0;
    try testing.expectError(error.NoSpace, vol.create(vol.root, "more", false));
    vol.free = free;
    const extra = try vol.create(vol.root, "more", false);
    try testing.expectEqual(free - 1, vol.free);
    disk.fail_flush = true;
    try testing.expectError(error.IoError, vol.write(extra, 0, "X"));
    const writes = disk.writes;
    try testing.expectError(error.IoError, vol.unlink(vol.root, "more", false));
    try testing.expectEqual(writes, disk.writes);
}

test "nested FAT32 directories preserve names, resolve colliding aliases and release closed trees" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    const folder = "Project Notes";
    const sub = "archive \u{1f4c1}";
    const original = "project-notes.txt";
    const free = total - root - 8;
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        const outer = try vol.create(vol.root, folder, true);
        const parent = outer.subdir.?;
        const dir = (try vol.create(parent, sub, true)).subdir.?;
        _ = try vol.create(dir, "projec~1.txt", false);
        const a = try vol.create(dir, original, false);
        const b = try vol.create(dir, "project-backup.txt", false);
        try testing.expectEqual(a, try vol.lookup(dir, "PROJEC~2.TXT"));
        try testing.expectEqual(b, try vol.lookup(dir, "projec~3.txt"));
        try testing.expectError(error.AlreadyExists, vol.create(dir, "PROJEC~3.TXT", true));
        try testing.expectError(error.AlreadyExists, vol.create(dir, "Project-Notes.txt", false));
        try testing.expectError(error.NotADirectory, vol.unlink(dir, original, true));
        try testing.expectError(error.IsADirectory, vol.unlink(vol.root, folder, false));
        try testing.expectError(error.IsADirectory, vol.write(outer, 0, "x"));
        try testing.expectError(error.NotEmpty, vol.unlink(parent, sub, true));
        try testing.expectError(error.NotFound, vol.lookup(parent, original));
        try testing.expectEqual(4, try vol.write(a, 0, "data"));
    }
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        const outer = try vol.lookup(vol.root, "PROJECT notes");
        try testing.expectEqualStrings(folder, outer.name);
        const child = try vol.lookup(outer.subdir.?, sub);
        const dir = child.subdir.?;
        const file = try vol.lookup(dir, "projec~2.txt");
        try testing.expectEqualStrings(original, file.name);
        var buf: [4]u8 = undefined;
        try testing.expectEqual(4, try vol.read(file, 0, &buf));
        try testing.expectEqualStrings("data", &buf);
        file.handles.store(1, .release);
        try testing.expectError(error.Busy, vol.unlink(dir, original, false));
        file.handles.store(0, .release);
        for (1..4) |i| {
            var alias: [12]u8 = undefined;
            try vol.unlink(dir, try std.fmt.bufPrint(&alias, "projec~{d}.txt", .{i}), false);
        }
        child.handles.store(1, .release);
        try testing.expectError(error.Busy, vol.unlink(outer.subdir.?, sub, true));
        child.handles.store(0, .release);
        try vol.unlink(outer.subdir.?, sub, true);
        try vol.unlink(vol.root, folder, true);
        try testing.expectEqual(free, vol.free);
    }
    const clean = try Volume.mount(testing.allocator, device);
    defer clean.deinit();
    try testing.expectEqual(free, clean.free);
    try testing.expectEqual(0, clean.root.records.items.len);
}

test "VFAT sequences cross fragmented directory pages and reuse deleted slots" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    const full_slots = "abcdefghijklmnopqrstuvwxyz";
    const longest: [128]u8 = @splat('x');
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        const dir = (try vol.create(vol.root, "dir", true)).subdir.?;
        for (0..13) |i| {
            var buf: [8]u8 = undefined;
            _ = try vol.create(dir, try std.fmt.bufPrint(&buf, "f{d}", .{i}), false);
        }
        const first = try vol.lookup(dir, "f0");
        _ = try vol.write(first, 0, "reserved");
        const free = vol.free;
        const writes = disk.writes;
        vol.free = 1;
        try testing.expectError(error.NoSpace, vol.create(dir, full_slots, true));
        try testing.expectEqual(writes, disk.writes);
        vol.free = free;
        const entry = try vol.create(dir, full_slots, false);
        try testing.expectEqual(17, entry.index);
        try testing.expectEqual(0x42, disk.bytes[root + 8][480]);
        try testing.expectEqual(0x01, disk.bytes[root + 10][0]);
        try testing.expectEqualStrings("ABCDEF~1   ", disk.bytes[root + 10][32..43]);
        try testing.expectEqual(first, try vol.lookup(dir, "f0"));
        _ = try vol.create(dir, &longest, false);
    }
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        const dir = (try vol.lookup(vol.root, "dir")).subdir.?;
        try testing.expectEqualStrings(&longest, (try vol.lookup(dir, &longest)).name);
        try vol.unlink(dir, full_slots, false);
        try testing.expectEqual(0xe5, disk.bytes[root + 8][480]);
        try testing.expectEqual(0xe5, disk.bytes[root + 10][0]);
        const replacement = try vol.create(dir, "abcdefghijkl\u{1f4c4}.txt", false);
        try testing.expectEqual(17, replacement.index);
    }
    const vol = try Volume.mount(testing.allocator, device);
    defer vol.deinit();
    const dir = (try vol.lookup(vol.root, "dir")).subdir.?;
    try testing.expectError(error.NotFound, vol.lookup(dir, full_slots));
    try testing.expectEqualStrings("abcdefghijkl\u{1f4c4}.txt", (try vol.lookup(dir, "abcdef~1.txt")).name);
}

test "FAT32 rejects invalid UTF-8, malformed VFAT slots, cycles and bad parent links without writing" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const device = disk.device();
    {
        const vol = try Volume.mount(testing.allocator, device);
        defer vol.deinit();
        for ([_][]const u8{ ".", "..", "a ", "a.", "a/b", "a:b", "\xff", "\xed\xa0\x80" }) |bad| {
            try testing.expectError(error.InvalidPath, vol.create(vol.root, bad, false));
        }
        try testing.expectEqual(0, disk.writes);
        const dir = (try vol.create(vol.root, "Long Folder Name", true)).subdir.?;
        _ = try vol.create(dir, "child", true);
    }
    const writes = disk.writes;
    for ([_]usize{ 0, 13, 32, 45, 64, 64 + 26 }) |offset| {
        disk.bytes[root][offset] ^= 1;
        try testing.expectError(error.IoError, Volume.mount(testing.allocator, device));
        disk.bytes[root][offset] ^= 1;
    }
    for ([_]usize{ root + 8, root + 9 }) |idx| {
        for ([_]usize{ 26, 58 }) |offset| {
            disk.bytes[idx][offset] ^= 1;
            try testing.expectError(error.IoError, Volume.mount(testing.allocator, device));
            disk.bytes[idx][offset] ^= 1;
        }
    }
    disk.setLink(10, 10);
    try testing.expectError(error.IoError, Volume.mount(testing.allocator, device));
    try testing.expectEqual(writes, disk.writes);
}

fn createWithAllocationFailures(allocator: mem.Allocator) !void {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    {
        const vol = try Volume.mount(allocator, disk.device());
        defer vol.deinit();
        const dir = (try vol.create(vol.root, "parent", true)).subdir.?;
        const longest: [128]u8 = @splat('x');
        _ = try vol.create(dir, &longest, false);
        const before = disk.writes;
        _ = vol.create(dir, "a new subdirectory across two sectors", true) catch |err| {
            try testing.expectEqual(before, disk.writes);
            try testing.expectEqual(1, dir.records.items.len);
            try testing.expectError(error.NotFound, vol.lookup(dir, "a new subdirectory across two sectors"));
            return err;
        };
    }
    const restored = try Volume.mount(allocator, disk.device());
    defer restored.deinit();
}

test "FAT32 allocation failures clean up partial directory trees without publishing a new entry" {
    try testing.checkAllAllocationFailures(testing.allocator, createWithAllocationFailures, .{});
}

test "FAT32 moves live files and subtrees without cycles or stale directory links" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        const a = (try vol.create(vol.root, "a", true)).subdir.?;
        const b = (try vol.create(vol.root, "b", true)).subdir.?;
        const sub = (try vol.create(a, "sub", true)).subdir.?;
        const file = try vol.create(sub, "test", false);
        const other = try vol.create(b, "taken", false);
        _ = try vol.write(other, 0, "discarded");
        file.handles.store(1, .release);
        try testing.expectError(error.InvalidPath, vol.rename(vol.root, "a", sub, "cycle", false));
        try testing.expectError(error.IsADirectory, vol.rename(sub, "test", vol.root, "a", false));
        try testing.expectError(error.NotADirectory, vol.rename(vol.root, "a", b, "taken", false));
        try testing.expectError(error.NotEmpty, vol.rename(vol.root, "b", vol.root, "a", false));
        try testing.expectError(error.AlreadyExists, vol.rename(sub, "test", b, "taken", true));
        other.handles.store(1, .release);
        try testing.expectError(error.Busy, vol.rename(sub, "test", b, "taken", false));
        other.handles.store(0, .release);
        try vol.rename(sub, "test", b, "taken", false);
        try vol.rename(b, "taken", b, "TaKeN", false);
        try testing.expectEqual(file, try vol.lookup(b, "TAKEN"));
        _ = try vol.write(file, 0, "new");
        _ = try vol.create(b, "empty", true);
        try vol.rename(a, "sub", b, "empty", false);
        try vol.rename(vol.root, "b", vol.root, "Project archive", false);
    }
    const mounted = try Volume.mount(testing.allocator, disk.device());
    defer mounted.deinit();
    const dir = (try mounted.lookup(mounted.root, "projec~1")).subdir.?;
    const file = try mounted.lookup(dir, "taken");
    try testing.expectEqualStrings("TaKeN", file.name);
    var bytes: [3]u8 = undefined;
    try testing.expectEqual(3, try mounted.read(file, 0, &bytes));
    try testing.expectEqualStrings("new", &bytes);
    try testing.expect((try mounted.lookup(dir, "empty")).parent == dir);
}

const Stamp = @import("disk_formats").timestamps.Stamp;
const dates = @import("disk_formats").dates;

fn leapDay2000() Stamp {
    return .{ .sec = 951_782_401, .nsec = 349_000_000 };
}

fn leapDay2024() Stamp {
    return .{ .sec = 1_709_208_007, .nsec = 125_456_789 };
}

const Mutation = enum { replace, grow, extend, shrink, truncate, unlink, mkdir, move, retime, overwrite };
const long_target = "final destination name.bin";

fn mutate(vol: *Volume, op: Mutation) !void {
    vol.useClock(leapDay2024);
    const dir = (try vol.lookup(vol.root, "folder")).subdir.?;
    switch (op) {
        .retime => try vol.setTimes(try vol.lookup(vol.root, "source"), .{}),
        .overwrite => _ = try vol.write(try vol.lookup(vol.root, "source"), 1, "Z"),
        .replace => try vol.rename(vol.root, "source", dir, long_target, false),
        .grow => _ = try vol.write(try vol.lookup(vol.root, "source"), 1, &@as([1100]u8, @splat(42))),
        .extend => try vol.resize(try vol.lookup(vol.root, "source"), 1025),
        .shrink => try vol.resize(try vol.lookup(vol.root, "pad"), 513),
        .truncate => try vol.truncate(try vol.lookup(vol.root, "source")),
        .unlink => try vol.unlink(dir, long_target, false),
        .mkdir => _ = try vol.create(dir, "another subdirectory", true),
        .move => try vol.rename(vol.root, "nested", dir, "child folder", false),
    }
}

fn validateState(vol: *Volume, op: Mutation, free: u32) !bool {
    const dir = (try vol.lookup(vol.root, "folder")).subdir.?;
    const source = vol.lookup(vol.root, "source") catch |e| if (e == error.NotFound) null else return e;
    const target = vol.lookup(dir, long_target) catch |e| if (e == error.NotFound) null else return e;
    const nested = vol.lookup(vol.root, "nested") catch |e| if (e == error.NotFound) null else return e;
    const moved = vol.lookup(dir, "child folder") catch |e| if (e == error.NotFound) null else return e;
    const added = vol.lookup(dir, "another subdirectory") catch |e| if (e == error.NotFound) null else return e;
    const after = switch (op) {
        .retime, .overwrite => source.?.times.modify.sec == dates.modify(leapDay2024()).sec,
        .replace => source == null,
        .grow, .extend => source.?.size() > 3,
        .shrink => (try vol.lookup(vol.root, "pad")).size() == 513,
        .truncate => source.?.size() == 0,
        .unlink => target == null,
        .move => moved != null,
        .mkdir => added != null,
    };
    const initial = dates.create(leapDay2000());
    const changed = dates.create(leapDay2024());
    const parent_changed = after and (op == .replace or op == .move or op == .mkdir or op == .unlink);
    try testing.expectEqual(if (parent_changed) changed.modify else initial.modify, dir.owner.?.times.modify);
    if (source) |file| {
        const modified = after and (op == .grow or op == .extend or op == .truncate or op == .retime or op == .overwrite);
        try testing.expectEqual(initial.birth, file.times.birth);
        try testing.expectEqual(if (modified) changed.modify else initial.modify, file.times.modify);
        try testing.expectEqual(if (after and op == .retime) changed.access else initial.access, file.times.access);
    }
    if (added) |directory| try testing.expectEqual(changed.birth, directory.times.birth);
    try testing.expectEqual(after and op == .move, nested == null);
    try testing.expectEqual(after and op == .move, moved != null);
    try testing.expectEqual(after and op == .mkdir, added != null);
    try testing.expectEqual(after and op == .replace, source == null);
    try testing.expectEqual(after and op == .unlink, target == null);
    var data: [1200]u8 = undefined;
    if (target) |file| {
        const n = try vol.read(file, 0, &data);
        try testing.expectEqualStrings(if (after and op == .replace) "abc" else "old", data[0..n]);
    }
    if (source) |file| {
        const n = try vol.read(file, 0, &data);
        if (after and op == .extend) {
            try testing.expect(n == 1025 and mem.eql(u8, data[0..3], "abc") and mem.allEqual(u8, data[3..n], 0));
        } else if (after and op == .grow) {
            try testing.expect(n == 1101 and data[0] == 'a' and mem.allEqual(u8, data[1..n], 42));
        } else if (after and op == .overwrite) {
            try testing.expectEqualStrings("aZc", data[0..n]);
        } else try testing.expectEqualStrings(if (after and op == .truncate) "" else "abc", data[0..n]);
    }
    const final_free = switch (op) {
        .grow, .extend => free - 2,
        .shrink => free + 111,
        .mkdir => free - 1,
        .move, .retime, .overwrite => free,
        else => free + 1,
    };
    try testing.expectEqual(if (after) final_free else free, vol.free);
    return after;
}

test "FAT32 recovers every sector and flush cut during ten mutations and repeated replay" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    var free: u32 = undefined;
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        vol.useClock(leapDay2000);
        const dir = (try vol.create(vol.root, "folder", true)).subdir.?;
        _ = try vol.create(vol.root, "nested", true);
        // Keep the growing file close to a FAT-sector boundary. The next
        // allocation crosses that boundary while the original chain is live.
        _ = try vol.write(try vol.create(vol.root, "pad", false), 112 * 512, "x");
        _ = try vol.write(try vol.create(vol.root, "source", false), 0, "abc");
        for (0..13) |i| {
            var buf: [12]u8 = undefined;
            _ = try vol.create(dir, try std.fmt.bufPrint(&buf, "x{d}", .{i}), false);
        }
        _ = try vol.write(try vol.create(dir, long_target, false), 0, "old");
        free = vol.free;
    }
    const initial = try testing.allocator.dupe(Sector, disk.bytes);
    defer testing.allocator.free(initial);
    for (std.enums.values(Mutation)) |op| {
        var cut: usize = 0;
        var rolled_back = false;
        var replayed = false;
        while (cut < 192) : (cut += 1) {
            @memcpy(disk.bytes, initial);
            const vol = try Volume.mount(testing.allocator, disk.device());
            disk.remaining = cut;
            const success = if (mutate(vol, op)) true else |err| blk: {
                try testing.expectEqual(error.IoError, err);
                try testing.expect(vol.failed);
                break :blk false;
            };
            vol.deinit();
            if (disk.bytes[tail][28] != 0) {
                // Interrupt recovery itself, then start over from that image.
                disk.remaining = 1;
                if (Volume.mount(testing.allocator, disk.device())) |unexpected| {
                    unexpected.deinit();
                    return error.UnexpectedSuccess;
                } else |err| try testing.expectEqual(error.IoError, err);
            }
            disk.remaining = null;
            const projected = try inspectUnchanged(&disk);
            const mounted = try Volume.mount(testing.allocator, disk.device());
            defer mounted.deinit();
            try testing.expectEqualStrings(@tagName(mounted.recovery), @tagName(projected.status));
            try testing.expectEqual(mounted.free, projected.free_clusters);
            const after = try validateState(mounted, op, free);
            if (success) {
                try testing.expect(after and rolled_back and replayed);
                break;
            }
            if (after) replayed = true else rolled_back = true;
        } else return error.NoCommit;
    }
}

test "FAT32 rejects corrupt recovery records before writing to the device" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    disk.bytes[tail][9] ^= 1;
    try expectProblem(&disk, "InvalidJournal", total);
    try testing.expectError(error.IoError, Volume.mount(testing.allocator, disk.device()));
    try testing.expectEqual(0, disk.writes);
}

test "FAT32 access dates and explicit times follow the record through a move and remount" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const old = dates.create(leapDay2000());
    const recent = dates.create(leapDay2024());
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        vol.useClock(leapDay2000);
        const folder = try vol.create(vol.root, "reports", true);
        const entry = try vol.create(vol.root, "February.txt", false);
        _ = try vol.write(entry, 0, "calendar");
        vol.useClock(leapDay2024);
        try vol.rename(vol.root, "February.txt", folder.subdir.?, long_target, false);
        try testing.expectEqual(old.birth, entry.times.birth);
        try testing.expectEqual(old.modify, entry.times.modify);
        try testing.expectEqual(leapDay2024(), entry.times.change);
        try testing.expectEqual(recent.modify, folder.times.modify);
        try vol.accessed(entry);
        try testing.expectEqual(recent.access, entry.times.access);
        try vol.setTimes(entry, .{ .access = .keep, .modify = .{ .exact = .{ .sec = 2_147_483_649 } } });
        // A second read on this UTC day and two omitted fields require no I/O.
        disk.remaining = 0;
        try vol.accessed(entry);
        try vol.setTimes(entry, .{ .access = .keep, .modify = .keep });
        disk.remaining = null;
    }
    _ = try inspectUnchanged(&disk);
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    const folder = try vol.lookup(vol.root, "reports");
    const file = try vol.lookup(folder.subdir.?, long_target);
    try testing.expectEqual(recent.modify, folder.times.modify);
    try testing.expectEqual(old.birth, file.times.birth);
    try testing.expectEqual(recent.access, file.times.access);
    try testing.expectEqual(2_147_483_648, file.times.modify.sec);
    try testing.expectEqual(file.times.modify, file.times.change);
    try testing.expectEqual(8, file.size());
}

test "FAT32 validates the entire redo set before repairing the first mirror" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    const file = try vol.create(vol.root, "data", false);
    _ = try vol.write(file, 0, "old");
    // Leave a committed update pending even if journal I/O counts change.
    const initial = try testing.allocator.dupe(Sector, disk.bytes);
    defer testing.allocator.free(initial);
    var cut: usize = 0;
    while (cut < 128) : (cut += 1) {
        @memcpy(disk.bytes, initial);
        const mounted = try Volume.mount(testing.allocator, disk.device());
        defer mounted.deinit();
        disk.remaining = cut;
        _ = mounted.write(try mounted.lookup(mounted.root, "data"), 1, &@as([700]u8, @splat(1))) catch |e| {
            try testing.expectEqual(error.IoError, e);
            disk.remaining = null;
            if (disk.bytes[tail][28] != 0) break;
            continue;
        };
        return error.MissedCommit;
    } else return error.MissedCommit;
    const writes = disk.writes;
    disk.bytes[tail + 16][77] ^= 1;
    try expectProblem(&disk, "InvalidJournal", total);
    try testing.expectError(error.IoError, Volume.mount(testing.allocator, disk.device()));
    try testing.expectEqual(writes, disk.writes);
    disk.bytes[tail + 16][77] ^= 1;
    disk.bytes[fat_start + fat_len + 8][16] ^= 1;
    try expectProblem(&disk, "FatMirrorMismatch", fat_start + 8);
    try testing.expectError(error.IoError, Volume.mount(testing.allocator, disk.device()));
    try testing.expectEqual(writes, disk.writes);
}

fn moveWithAllocationFailures(allocator: mem.Allocator) !void {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const vol = try Volume.mount(allocator, disk.device());
    defer vol.deinit();
    const dir = (try vol.create(vol.root, "folder", true)).subdir.?;
    const file = try vol.create(vol.root, "before", false);
    const longest: [128]u8 = @splat('z');
    _ = try vol.create(dir, &longest, false);
    const before = disk.writes;
    const dest = "another long name across a page boundary.txt";
    vol.rename(vol.root, "before", dir, dest, false) catch |err| {
        try testing.expectEqual(before, disk.writes);
        try testing.expectEqual(file, try vol.lookup(vol.root, "before"));
        try testing.expectError(error.NotFound, vol.lookup(dir, dest));
        return err;
    };
    try testing.expectEqual(file, try vol.lookup(dir, dest));
}

test "FAT32 move allocation failures leave the original namespace intact" {
    try testing.checkAllAllocationFailures(testing.allocator, moveWithAllocationFailures, .{});
}

test "FAT32 resize preserves a partial sector, releases the suffix and never exposes stale bytes" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        const file = try vol.create(vol.root, "resize.bin", false);
        const initial = vol.free;
        _ = try vol.write(file, 0, &@as([1536]u8, @splat(0xad)));
        try vol.resize(file, 513);
        try testing.expectEqual(initial - 2, vol.free);
        try vol.resize(file, 512);
        try testing.expectEqual(initial - 1, vol.free);
        try vol.resize(file, 37);
        try vol.resize(file, 40);
        try vol.resize(file, 4099);
        try testing.expectEqual(initial - 9, vol.free);
        try testing.expectError(error.NoSpace, vol.resize(file, std.math.maxInt(u32)));
        try testing.expectError(error.NoSpace, vol.resize(file, std.math.maxInt(u64)));
        try testing.expect(!vol.failed);
        try testing.expectEqual(4099, file.size());
    }
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    const file = try vol.lookup(vol.root, "resize.bin");
    var bytes: [4100]u8 = undefined;
    try testing.expectEqual(4099, try vol.read(file, 0, &bytes));
    try testing.expect(mem.allEqual(u8, bytes[0..37], 0xad));
    try testing.expect(mem.allEqual(u8, bytes[37..4099], 0));
    try vol.resize(file, 0);
    try vol.resize(file, 0);
    try testing.expectEqual(0, file.size());
}

fn inspectUnchanged(disk: *Disk) !audit.Report {
    const snapshot = try testing.allocator.dupe(Sector, disk.bytes);
    defer testing.allocator.free(snapshot);
    const writes = disk.writes;
    const report = try audit.inspect(testing.allocator, disk.device());
    try testing.expectEqual(writes, disk.writes);
    try testing.expect(mem.eql(u8, mem.sliceAsBytes(snapshot), mem.sliceAsBytes(disk.bytes)));
    return report;
}

fn expectProblem(disk: *Disk, problem: []const u8, sector: u64) !void {
    const report = try inspectUnchanged(disk);
    try testing.expectEqual(audit.Status.corrupt, report.status);
    try testing.expectEqualStrings(problem, report.problem.?);
    try testing.expectEqual(sector, report.location.?.sector);
}

test "offline inspection rejects invalid geometry, partial sectors, damaged backups and FAT mirrors" {
    try testing.expectEqualStrings("EmptyImage", (try audit.inspectImage(testing.allocator, "")).problem.?);
    try testing.expectEqualStrings("PartialSector", (try audit.inspectImage(testing.allocator, "x")).problem.?);
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    disk.bytes[0][13] = 0;
    try expectProblem(&disk, "InvalidGeometry", 0);
    disk.bytes[0][13] = 1;
    disk.bytes[0][48] = 1;
    disk.bytes[0][50] = 6;
    try expectProblem(&disk, "BackupBootMismatch", 6);
    disk.bytes[6] = disk.bytes[0];
    try expectProblem(&disk, "InvalidFsInfo", 1);
    const fsi = &disk.bytes[1];
    mem.writeInt(u32, fsi[0..4], 0x41615252, .little);
    mem.writeInt(u32, fsi[484..488], 0x61417272, .little);
    @memset(fsi[488..496], 0xff);
    mem.writeInt(u32, fsi[508..512], 0xaa550000, .little);
    try expectProblem(&disk, "BackupFsInfoMismatch", 7);
    disk.bytes[7] = fsi.*;
    try testing.expectEqual(audit.Status.clean, (try inspectUnchanged(&disk)).status);
    disk.bytes[fat_start + fat_len][400] ^= 1;
    try expectProblem(&disk, "FatMirrorMismatch", fat_start);
    const loc = (try inspectUnchanged(&disk)).location.?;
    try testing.expectEqual(100, loc.cluster.?);
    try testing.expectEqual(fat_start + fat_len, loc.other_sector.?);
}

test "offline cluster owners distinguish loops, shared chains, invalid links, length errors and orphans" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        _ = try vol.write(try vol.create(vol.root, "a", false), 512, "A");
        _ = try vol.write(try vol.create(vol.root, "b", false), 0, "B");
    }
    const good = try inspectUnchanged(&disk);
    try testing.expectEqual(audit.Status.clean, good.status);
    try testing.expectEqual(2, good.files);
    try testing.expectEqual(514, good.bytes);
    try testing.expectEqual(11, good.used_clusters);
    disk.setLink(10, 10);
    try expectProblem(&disk, "ClusterCycle", root);
    disk.setLink(10, 12);
    try expectProblem(&disk, "CrossLinkedCluster", root);
    const cross = (try inspectUnchanged(&disk)).location.?;
    try testing.expectEqual(12, cross.cluster.?);
    try testing.expectEqual(1, cross.slot.?);
    try testing.expectEqual(0, cross.other_slot.?);
    disk.setLink(10, 0x0fff_fff7);
    try expectProblem(&disk, "InvalidFatLink", root);
    disk.setLink(10, 0);
    try expectProblem(&disk, "ReferencedFreeCluster", root);
    disk.setLink(10, 0x0fff_ffff);
    try expectProblem(&disk, "ShortChain", root);
    disk.setLink(10, 11);
    disk.setLink(11, 13);
    disk.setLink(13, 0x0fff_ffff);
    try expectProblem(&disk, "LongChain", root);
    disk.setLink(11, 0x0fff_ffff);
    try expectProblem(&disk, "OrphanCluster", fat_start);
    try testing.expectEqual(1, (try inspectUnchanged(&disk)).orphan_clusters);
    disk.setLink(13, 0);
    disk.bytes[root][32] = 'A';
    try expectProblem(&disk, "DuplicateName", root);
}

test "offline directory scan verifies long names across sectors, dot links and end markers" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    {
        const vol = try Volume.mount(testing.allocator, disk.device());
        defer vol.deinit();
        const dir = (try vol.create(vol.root, "dir", true)).subdir.?;
        for (0..13) |i| {
            var buf: [8]u8 = undefined;
            _ = try vol.create(dir, try std.fmt.bufPrint(&buf, "x{d}", .{i}), false);
        }
        _ = try vol.create(dir, "cross-sector \xc3\xa9 file.txt", false);
    }
    const good = try inspectUnchanged(&disk);
    try testing.expectEqual(audit.Status.clean, good.status);
    try testing.expectEqual(2, good.directories);
    try testing.expectEqual(1, good.long_names);
    const sub = root + 8;
    disk.bytes[sub][32 + 26] = 2;
    try expectProblem(&disk, "InvalidDotEntry", sub);
    disk.bytes[sub][32 + 26] = 0;
    disk.bytes[sub][15 * 32 + 13] ^= 1;
    try expectProblem(&disk, "InvalidLongSlot", sub + 1);
    disk.bytes[sub][15 * 32 + 13] ^= 1;
    disk.bytes[sub + 1][32 + 1] = 'F';
    try expectProblem(&disk, "InvalidLongName", sub + 1);
    disk.bytes[sub + 1][32] = 0;
    try expectProblem(&disk, "DanglingLongName", sub + 1);
    disk.bytes[sub][2 * 32] = 0;
    try expectProblem(&disk, "EntryAfterEnd", sub);
}

fn auditAllocation(allocator: mem.Allocator, disk: *Disk) !void {
    try testing.expectEqual(audit.Status.clean, (try audit.inspect(allocator, disk.device())).status);
}

test "offline scan releases partial state after allocation failure without any device writes" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const vol = try Volume.mount(testing.allocator, disk.device());
    defer vol.deinit();
    _ = try vol.create(vol.root, "file with a long name", false);
    const before = disk.writes;
    try testing.checkAllAllocationFailures(testing.allocator, auditAllocation, .{&disk});
    try testing.expectEqual(before, disk.writes);
}

test "offline and mount reject duplicate redo destinations and out-of-range page numbers before writes" {
    var disk = try Disk.init();
    defer testing.allocator.free(disk.bytes);
    const header = &disk.bytes[tail];
    const ids = &disk.bytes[tail + 1];
    const Crc = std.hash.Crc32;
    mem.writeInt(u32, header[28..32], 2, .little);
    for ([_]u32{ root / 8, total / 8, 0xffff_ffff }) |dest| {
        // Recompute the digest so only the destination check can catch this.
        var crc = Crc.init();
        for ([_]u32{ root / 8, dest }, 0..) |id, i| {
            const bytes = ids[4 * i ..][0..4];
            mem.writeInt(u32, bytes, id, .little);
            crc.update(bytes);
            crc.update(mem.sliceAsBytes(disk.bytes[tail + 16 + i * 8 ..][0..8]));
        }
        mem.writeInt(u32, header[32..36], crc.final(), .little);
        mem.writeInt(u32, header[508..512], Crc.hash(header[0..508]), .little);
        try expectProblem(&disk, "InvalidJournal", total);
        try testing.expectError(error.IoError, Volume.mount(testing.allocator, disk.device()));
    }
    try testing.expectEqual(0, disk.writes);
}

fn sampleDisk(kind: @import("disk_formats").fatfs.Family) !@import("memory.zig") {
    const Buffer = @import("memory.zig");
    const sectors: usize = switch (kind) {
        .fat12 => 2880,
        .fat16 => 8192,
        .fat32 => 70000,
        .exfat => 32768,
    };
    var buffer = try Buffer.init(testing.allocator, (sectors + audit.tail_sectors) * 512);
    errdefer buffer.deinit();
    var data = buffer.device();
    data.sectors = sectors;
    var fs: @import("disk_formats").fatfs = undefined;
    try fs.format(data, kind);
    defer fs.deinit();
    try @import("disk_formats").storage.protect(buffer.device());
    return buffer;
}

test "all FatFs families share Unicode case folding, long names, gaps and time preservation on remount" {
    for (std.enums.values(@import("disk_formats").fatfs.Family)) |kind| {
        var buffer = try sampleDisk(kind);
        defer buffer.deinit();
        const disk = buffer.device();
        {
            const vol = try Volume.mount(testing.allocator, disk);
            defer vol.deinit();
            vol.useClock(leapDay2000);
            try testing.expectEqual(kind, vol.fs.family);
            const dir = (try vol.create(vol.root, "Reports", true)).subdir.?;
            const file = try vol.create(dir, "résumé \u{1f4c4}.txt", false);
            try testing.expectEqual(file, try vol.lookup(dir, "RÉSUMÉ \u{1f4c4}.txt"));
            try testing.expectError(error.AlreadyExists, vol.create(dir, "RÉSUMÉ \u{1f4c4}.txt", false));
            _ = try vol.write(file, 511, "abcdefgh");
            _ = try vol.write(try vol.create(vol.root, "fragment", false), 0, "block");
            _ = try vol.write(file, 8193, "tail");
            try vol.resize(file, 512);
            try vol.resize(file, 8193);
            vol.useClock(leapDay2024);
            try vol.rename(vol.root, "Reports", vol.root, "Archive", false);
            _ = try vol.write(file, 8193, "tail");
        }
        const restored = try Volume.mount(testing.allocator, disk);
        defer restored.deinit();
        const saved = (try restored.lookup(restored.root, "archive")).subdir.?;
        const file = try restored.lookup(saved, "RÉSUMÉ \u{1f4c4}.txt");
        try testing.expectEqualStrings("résumé \u{1f4c4}.txt", file.name);
        try testing.expectEqual(dates.create(leapDay2000()).birth, file.times.birth);
        try testing.expectEqual(dates.modify(leapDay2024()), file.times.modify);
        var buf: [8197]u8 = undefined;
        try testing.expectEqual(buf.len, try restored.read(file, 0, &buf));
        try testing.expect(mem.allEqual(u8, buf[0..511], 0));
        try testing.expectEqual('a', buf[511]);
        try testing.expect(mem.allEqual(u8, buf[512..8193], 0));
        try testing.expectEqualStrings("tail", buf[8193..]);
        try restored.unlink(saved, file.name, false);
        try restored.unlink(restored.root, "archive", true);
    }
}

test "FatFs checks ownership of shared clusters and allocation tables before publication" {
    for ([_]@import("disk_formats").fatfs.Family{ .fat12, .fat16, .exfat }) |kind| {
        var buffer = try sampleDisk(kind);
        defer buffer.deinit();
        const disk = buffer.device();
        var positions: [2]u32 = undefined;
        {
            const v = try Volume.mount(testing.allocator, disk);
            defer v.deinit();
            _ = try v.write(try v.create(v.root, "one", false), 0, "one");
            _ = try v.write(try v.create(v.root, "two", false), 0, "two");
            positions = v.fs.metadata();
        }
        if (kind == .exfat) {
            const bitmap = mem.readInt(u32, buffer.data[0][88..92], .little);
            buffer.data[bitmap][0] ^= 1;
        } else {
            const entries = &buffer.data[positions[1]];
            @memcpy(entries[32 + 26 .. 32 + 28], entries[26..28]);
        }
        const digest = std.hash.Crc32.hash(mem.sliceAsBytes(buffer.data));
        try testing.expectError(error.IoError, Volume.mount(testing.allocator, disk));
        try testing.expectEqual(digest, std.hash.Crc32.hash(mem.sliceAsBytes(buffer.data)));
    }
}

const Cut = struct {
    disk: block.Device,
    cut: bool = false,

    fn device(self: *Cut) block.Device {
        return .{ .sectors = self.disk.sectors, .context = self, .ops = &.{ .read = read, .writer = .{ .write = write, .flush = flush } } };
    }
    fn read(ctx: *anyopaque, lba: u64, dst: *Sector) block.Error!void {
        const self: *Cut = @ptrCast(@alignCast(ctx));
        try self.disk.read(lba, dst);
    }
    fn write(ctx: *anyopaque, lba: u64, src: *const Sector) block.Error!void {
        const self: *Cut = @ptrCast(@alignCast(ctx));
        if (self.cut and lba < self.disk.sectors - audit.tail_sectors) return error.IoError;
        try self.disk.write(lba, src);
    }
    fn flush(ctx: *anyopaque) block.Error!void {
        const self: *Cut = @ptrCast(@alignCast(ctx));
        try self.disk.flush();
    }
};

test "FatFs validates committed growth and replays it once across all four families" {
    const images = @import("fat.zig");
    for (std.enums.values(@import("disk_formats").fatfs.Family)) |kind| {
        var buffer = try sampleDisk(kind);
        defer buffer.deinit();
        var cut: Cut = .{ .disk = buffer.device() };
        const length = 256 * 1024 + 1;
        {
            const v = try Volume.mount(testing.allocator, cut.device());
            defer v.deinit();
            const f = try v.create(v.root, "interrupted-edit", false);
            _ = try v.write(f, 0, "start");
            cut.cut = true;
            // Include a pending exFAT usage percentage change in the boot page.
            try testing.expectError(error.IoError, v.resize(f, length));
            try testing.expect(v.failed);
        }
        const data = mem.sliceAsBytes(buffer.data);
        const before = std.hash.Crc32.hash(data);
        const report = try images.inspectSnapshot(testing.allocator, data);
        try testing.expectEqual(audit.Status.replay, report.status);
        try testing.expectEqual(kind, report.family.?);
        try testing.expectEqual(length, report.bytes);
        try testing.expectEqual(before, std.hash.Crc32.hash(data));
        cut.cut = false;
        for ([_]bool{ true, false }) |replayed| {
            const v = try Volume.mount(testing.allocator, cut.device());
            defer v.deinit();
            try testing.expectEqual(replayed, v.recovery == .replay);
            const file = try v.lookup(v.root, "interrupted-edit");
            try testing.expectEqual(length, file.size());
            var buf: [5]u8 = undefined;
            try testing.expectEqual(5, try v.read(file, 0, &buf));
            try testing.expectEqualStrings("start", &buf);
            try testing.expectEqual(5, try v.read(file, length - 5, &buf));
            try testing.expect(mem.allEqual(u8, &buf, 0));
        }
    }
}

test "FAT read-only attributes survive an imported volume and block mutation" {
    var buffer = try sampleDisk(.fat32);
    defer buffer.deinit();
    const disk = buffer.device();
    {
        const v = try Volume.mount(testing.allocator, disk);
        defer v.deinit();
        const file = try v.create(v.root, "keep", false);
        _ = try v.write(file, 0, "text");
        const pos = v.fs.metadata();
        buffer.data[pos[1]][11] |= 1;
    }
    const v = try Volume.mount(testing.allocator, disk);
    defer v.deinit();
    const f = try v.lookup(v.root, "keep");
    try testing.expect(f.readonly);
    try testing.expectError(error.PermissionDenied, v.write(f, 0, "bad!"));
    try testing.expectError(error.PermissionDenied, v.resize(f, 2));
    try testing.expectError(error.PermissionDenied, v.unlink(v.root, "keep", false));
    try testing.expectError(error.PermissionDenied, v.rename(v.root, "keep", v.root, "new", false));
}
