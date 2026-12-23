//! Layer 3 independent FAT32 audit for protected volumes.
//! The caller supplies an offline device. Every access is a bounded read and
//! all scan state belongs to this invocation, including the recovery overlay.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const Storage = @import("fat_storage.zig");
/// Any additional sectors belong to the same out-of-volume log as ext.
pub const tail_sectors = @import("block_journal.zig").tail_sectors;
const names = @import("vfat.zig");
const Sector = block.Sector;
const end_of_chain = 0x0fff_fff8;
const root_owner = std.math.maxInt(u32);

const Geometry = struct {
    reserved: u32,
    total: u32,
    fat_size: u32,
    data_start: u32,
    unit: u32,
    fs_info: u16,
    backup: u16,

    /// Decode a boot record against the actual device size.
    fn parse(boot: *const Sector, sectors: u64) !Geometry {
        const reserved = mem.readInt(u16, boot[14..16], .little);
        const unit: u32 = boot[13];
        const total = mem.readInt(u32, boot[32..36], .little);
        const fat_size = mem.readInt(u32, boot[36..40], .little);
        if (!mem.eql(u8, boot[82..90], "FAT32   ") or
            !mem.eql(u8, boot[510..], "\x55\xaa") or mem.readInt(u16, boot[11..13], .little) != @sizeOf(Sector) or
            unit == 0 or unit > 128 or !std.math.isPowerOfTwo(unit) or reserved < 8 or boot[16] != 2 or mem.readInt(u32, boot[17..21], .little) != 0 or
            mem.readInt(u16, boot[22..24], .little) != 0 or mem.readInt(u32, boot[28..32], .little) != 0 or
            mem.readInt(u32, boot[40..44], .little) != 0 or mem.readInt(u32, boot[44..48], .little) != 2 or
            total != sectors or total > 2 * 1024 * 1024 or fat_size == 0 or fat_size > 16384) return error.NotSupported;
        const data_start = reserved + 2 * fat_size;
        if (total < data_start + 65_525 * unit or (total - data_start) / unit + 2 > fat_size * 128) return error.IoError;

        const fs_info = mem.readInt(u16, boot[48..50], .little);
        const backup = mem.readInt(u16, boot[50..52], .little);
        if ((fs_info != 0 and fs_info != 1) or (backup != 0 and backup != 6)) return error.NotSupported;
        return .{
            .reserved = reserved,
            .total = total,
            .fat_size = fat_size,
            .data_start = data_start,
            .unit = unit,
            .fs_info = fs_info,
            .backup = backup,
        };
    }
};

/// A pending result means the projected volume is consistent but the
/// original image still requires the indicated recovery on mount.
pub const Status = enum { clean, replay, corrupt };

/// Zero-based home-sector and slot coordinates. The previous owner is a
/// directory entry location or sector zero for the root directory itself.
pub const Location = struct {
    sector: u64,
    slot: ?u32 = null,
    cluster: ?u32 = null,
    other_sector: ?u64 = null,
    other_slot: ?u32 = null,
};

/// Counts describe the projected namespace. On corruption the first
/// structural error stops the walk and counts may be partial.
pub const Report = struct {
    family: ?@import("fatfs.zig").Family = .fat32,
    status: Status = .clean,
    problem: ?[]const u8 = null,
    location: ?Location = null,
    sectors: u64,
    fat_sectors: u32 = 0,
    files: u32 = 0,
    directories: u32 = 0,
    long_names: u32 = 0,
    bytes: u64 = 0,
    used_clusters: u32 = 0,
    free_clusters: u32 = 0,
    orphan_clusters: u32 = 0,

    fn invalid(sectors: u64, problem: []const u8, sector: u64) Report {
        return .{ .status = .corrupt, .sectors = sectors, .problem = problem, .location = .{ .sector = sector } };
    }

    fn fail(self: *Report, problem: []const u8, loc: Location) error{Corrupt} {
        self.status = .corrupt;
        self.problem = problem;
        self.location = loc;
        return error.Corrupt;
    }
};

const Directory = struct {
    first: u32,
    parent: u32,
    owner: u32,
};

fn read32(bytes: []const u8, at: usize) u32 {
    return mem.readInt(u32, bytes[at..][0..4], .little);
}

fn firstCluster(entry: *const names.Entry) u32 {
    return (@as(u32, mem.readInt(u16, entry[20..22], .little)) << 16) | mem.readInt(u16, entry[26..28], .little);
}

fn location(owner: u32) Location {
    if (owner == root_owner) return .{ .sector = 0 };
    return .{ .sector = owner / 16, .slot = owner % 16 };
}

const Scan = struct {
    alloc: mem.Allocator,
    disk: block.Device,
    report: *Report,
    geometry: Geometry,
    links: []u32,
    owners: []u32,
    queue: std.ArrayList(Directory) = .empty,

    fn headers(self: *Scan) !void {
        var boot: Sector = undefined;
        var backup: Sector = undefined;
        const g = self.geometry;
        if (g.backup != 0) {
            try self.disk.read(0, &boot);
            try self.disk.read(g.backup, &backup);
            if (!mem.eql(u8, &boot, &backup)) return self.report.fail("BackupBootMismatch", .{ .sector = g.backup, .other_sector = 0 });
        }
        if (g.fs_info == 0) return;
        var info: Sector = undefined;
        try self.disk.read(g.fs_info, &info);
        const free = read32(&info, 488);
        const hint = read32(&info, 492);
        if (read32(&info, 0) != 0x4161_5252 or read32(&info, 484) != 0x6141_7272 or read32(&info, 508) != 0xaa55_0000 or
            (free != 0xffff_ffff and free > self.links.len - 2) or
            (hint != 0xffff_ffff and (hint < 2 or hint >= self.links.len)))
            return self.report.fail("InvalidFsInfo", .{ .sector = g.fs_info });
        if (g.backup != 0) {
            const sector = g.backup + g.fs_info;
            try self.disk.read(sector, &backup);
            if (!mem.eql(u8, &info, &backup)) return self.report.fail("BackupFsInfoMismatch", .{ .sector = sector, .other_sector = g.fs_info });
        }
    }

    fn tables(self: *Scan) !void {
        const g = self.geometry;
        for (0..g.fat_size) |i| {
            var primary: Sector = undefined;
            var secondary: Sector = undefined;
            const lba = g.reserved + i;
            try self.disk.read(lba, &primary);
            try self.disk.read(lba + g.fat_size, &secondary);
            for (0..128) |j| {
                const c: u32 = @intCast(i * 128 + j);
                const value = read32(&primary, j * 4);
                if (value != read32(&secondary, j * 4)) {
                    return self.report.fail("FatMirrorMismatch", .{ .sector = lba, .other_sector = lba + g.fat_size, .cluster = c });
                }
                if (c < self.links.len) self.links[c] = value & 0x0fff_ffff;
            }
        }
        if (self.links[0] != end_of_chain or self.links[1] < end_of_chain)
            return self.report.fail("InvalidReservedFatEntry", .{ .sector = g.reserved, .cluster = if (self.links[0] != end_of_chain) 0 else 1 });
    }

    // A sector and slot encode a unique nonzero owner without allocating
    // paths for every file. Comparing owner IDs distinguishes a loop from
    // two independent directory entries referring to the same cluster.
    fn claim(self: *Scan, cluster: u32, owner: u32) !u32 {
        var loc = location(owner);
        loc.cluster = cluster;
        if (cluster < 2 or cluster >= self.links.len) return self.report.fail("ClusterOutOfRange", loc);
        const previous = self.owners[cluster];
        if (previous == owner) return self.report.fail("ClusterCycle", loc);
        if (previous != 0) {
            const prior = location(previous);
            loc.other_sector = prior.sector;
            loc.other_slot = prior.slot;
            return self.report.fail("CrossLinkedCluster", loc);
        }
        self.owners[cluster] = owner;
        self.report.used_clusters += 1;
        const next = self.links[cluster];
        if (next == 0) return self.report.fail("ReferencedFreeCluster", loc);
        if (next < end_of_chain and (next < 2 or next >= self.links.len)) {
            loc.other_sector = self.geometry.reserved + cluster / 128;
            return self.report.fail("InvalidFatLink", loc);
        }
        return next;
    }

    fn file(self: *Scan, owner: u32, first: u32, size: u32) !void {
        const unit = self.geometry.unit * 512;
        const expected = (@as(u64, size) + unit - 1) / unit;
        if (first == 0 and size != 0) return self.report.fail("ShortChain", location(owner));
        var cluster = first;
        var count: usize = 0;
        if (first != 0) while (true) {
            cluster = try self.claim(cluster, owner);
            count += 1;
            if (cluster >= end_of_chain) break;
        };
        if (count != expected) {
            var loc = location(owner);
            loc.cluster = first;
            return self.report.fail(if (count < expected) "ShortChain" else "LongChain", loc);
        }
        self.report.files += 1;
        self.report.bytes += size;
    }

    const Index = std.StringHashMapUnmanaged(u32);

    fn remember(self: *Scan, index: *Index, arena: mem.Allocator, name: []const u8, owner: u32) !void {
        const key = try std.ascii.allocLowerString(arena, name);
        const entry = try index.getOrPut(arena, key);
        if (entry.found_existing and entry.value_ptr.* != owner) {
            var loc = location(owner);
            const other = location(entry.value_ptr.*);
            loc.other_sector = other.sector;
            loc.other_slot = other.slot;
            return self.report.fail("DuplicateName", loc);
        }
        entry.value_ptr.* = owner;
    }

    fn directory(self: *Scan, dir: Directory) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var index: Index = .empty;
        var cluster = dir.first;
        var ended = false;
        var decoder = names.Decoder{};
        var last_long: Location = undefined;
        while (true) {
            const next = try self.claim(cluster, dir.owner);
            const base = self.geometry.data_start + (cluster - 2) * self.geometry.unit;
            for (0..self.geometry.unit) |offset| {
                const sector = base + @as(u32, @intCast(offset));
                var data: Sector = undefined;
                try self.disk.read(sector, &data);
                for (0..16) |slot| {
                    const entry: *const names.Entry = data[slot * 32 ..][0..32];
                    const owner: u32 = sector * 16 + @as(u32, @intCast(slot));
                    const loc = location(owner);
                    if (dir.owner != root_owner and cluster == dir.first and offset == 0 and slot < 2) {
                        const target = if (slot == 0) dir.first else dir.parent;
                        if (!mem.eql(u8, entry[0..11], if (slot == 0) ".          " else "..         ") or
                            entry[11] != 0x10 or firstCluster(entry) != target or read32(entry, 28) != 0)
                            return self.report.fail("InvalidDotEntry", loc);
                        continue;
                    }
                    if (entry[0] == 0 or entry[0] == 0xe5) {
                        if (decoder.count != 0) return self.report.fail("DanglingLongName", last_long);
                        if (entry[0] == 0) ended = true;
                        continue;
                    }
                    if (ended) return self.report.fail("EntryAfterEnd", loc);
                    if (entry[11] == names.attr_long) {
                        decoder.push(entry) catch return self.report.fail("InvalidLongSlot", loc);
                        last_long = loc;
                        continue;
                    }
                    if (entry[11] == 0x08 and dir.owner == root_owner and decoder.count == 0 and firstCluster(entry) == 0 and read32(entry, 28) == 0) continue;
                    if (entry[11] & 0xc8 != 0) return self.report.fail("InvalidAttributes", loc);
                    const key = entry[0..11].*;
                    var buf: [names.max_bytes]u8 = undefined;
                    const name = decoder.finish(key, &buf) catch return self.report.fail(if (decoder.count != 0) "InvalidLongName" else "InvalidShortName", loc);
                    try self.remember(&index, arena.allocator(), name, owner);
                    if (decoder.count != 0) {
                        var alias: [12]u8 = undefined;
                        try self.remember(&index, arena.allocator(), names.shortDisplay(key, &alias), owner);
                        self.report.long_names += 1;
                    }
                    decoder = .{};
                    const first = firstCluster(entry);
                    const size = read32(entry, 28);
                    if (entry[11] & 0x10 != 0) {
                        if (size != 0) return self.report.fail("DirectoryHasSize", loc);
                        try self.queue.append(self.alloc, .{ .first = first, .parent = if (dir.owner == root_owner) 0 else dir.first, .owner = owner });
                    } else try self.file(owner, first, size);
                }
            }
            if (next >= end_of_chain) break;
            cluster = next;
        }
        if (decoder.count != 0) return self.report.fail("DanglingLongName", last_long);
        self.report.directories += 1;
    }

    fn run(self: *Scan) !void {
        try self.headers();
        try self.tables();
        defer self.queue.deinit(self.alloc);
        try self.queue.append(self.alloc, .{ .first = 2, .parent = 0, .owner = root_owner });
        var index: usize = 0;
        while (index < self.queue.items.len) : (index += 1) try self.directory(self.queue.items[index]);
        var orphan: ?Location = null;
        for (2..self.links.len) |i| {
            if (self.links[i] == 0) {
                self.report.free_clusters += 1;
            } else if (self.owners[i] == 0) {
                self.report.orphan_clusters += 1;
                if (orphan == null) orphan = .{ .sector = self.geometry.reserved + i / 128, .cluster = @intCast(i) };
            }
        }
        if (orphan) |loc| return self.report.fail("OrphanCluster", loc);
    }
};

/// Audit the logical volume using only Device.read. Report structural
/// corruption separately from a host read or allocation failure.
pub fn inspect(alloc: mem.Allocator, disk: block.Device) !Report {
    if (disk.sectors == 0) return Report.invalid(0, "EmptyImage", 0);
    var boot: Sector = undefined;
    try disk.read(0, &boot);
    const n = read32(&boot, 32);
    _ = Geometry.parse(&boot, n) catch return Report.invalid(disk.sectors, "InvalidGeometry", 0);
    var storage = Storage.open(alloc, disk) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.IoError => return Report.invalid(disk.sectors, "InvalidJournal", n),
        else => return Report.invalid(disk.sectors, "InvalidGeometry", 0),
    };
    defer storage.deinit();
    var report = try inspectProjected(alloc, storage.view());
    report.sectors = disk.sectors;
    if (report.status == .clean and storage.recovery == .replay) report.status = .replay;
    return report;
}

/// Verify both allocation tables and the complete tree before allowing replay.
pub fn inspectProjected(alloc: mem.Allocator, disk: block.Device) !Report {
    var report: Report = .{ .sectors = disk.sectors };
    var boot: Sector = undefined;
    try disk.read(0, &boot);
    const geometry = Geometry.parse(&boot, disk.sectors) catch return Report.invalid(disk.sectors, "InvalidGeometry", 0);
    report.fat_sectors = geometry.fat_size;
    const limit = (geometry.total - geometry.data_start) / geometry.unit + 2;
    const links = try alloc.alloc(u32, limit);
    defer alloc.free(links);
    const owners = try alloc.alloc(u32, limit);
    defer alloc.free(owners);
    @memset(owners, 0);
    var scan = Scan{ .alloc = alloc, .disk = disk, .geometry = geometry, .report = &report, .links = links, .owners = owners };
    scan.run() catch |err| switch (err) {
        error.Corrupt => {},
        else => return err,
    };
    return report;
}

const Image = struct {
    bytes: []const u8,

    fn read(ctx: *anyopaque, lba: u64, dst: *Sector) block.Error!void {
        const self: *const Image = @ptrCast(@alignCast(ctx));
        @memcpy(dst, self.bytes[lba * 512 ..][0..512]);
    }

    fn write(_: *anyopaque, _: u64, _: *const Sector) block.Error!void {
        return error.IoError;
    }

    fn flush(_: *anyopaque) block.Error!void {
        return error.IoError;
    }
};

/// Inspect a read-only image in memory. The adapter has no writable handle.
pub fn inspectImage(allocator: mem.Allocator, bytes: []const u8) !Report {
    const sectors = bytes.len / 512;
    if (bytes.len % 512 != 0) return Report.invalid(sectors, "PartialSector", sectors);
    var image = Image{ .bytes = bytes };
    return inspect(allocator, .{ .context = &image, .sectors = sectors, .ops = &.{ .read = Image.read, .write = Image.write, .flush = Image.flush } });
}
