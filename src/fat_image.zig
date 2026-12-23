//! Layer 3 host adapter for FatFs data disks and EFI partitions. Formatting
//! operates only on fresh private storage. Publication never replaces a file.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Buffer = @import("drivers/block/memory.zig");
const Driver = @import("subsystems/vfs/fatfs.zig");
const Volume = @import("subsystems/vfs/fat_volume.zig").Volume;
const Storage = @import("subsystems/vfs/fat_storage.zig");
const journal = @import("subsystems/vfs/block_journal.zig");
const audit = @import("subsystems/vfs/fat_audit.zig");
const Host = @import("drivers/block/file.zig");

/// Disk choices available to the launcher and offline utilities.
pub const Family = Driver.Family;

fn length(family: Family) usize {
    return switch (family) {
        .fat12 => 2880,
        .fat16 => 32768,
        .fat32 => 128000,
        .exfat => 131072,
    };
}

fn install(fs: *Driver, name: []const u8, bytes: ?[]const u8) !void {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ fs.prefix(), name }, 0);
    try fs.create(path, bytes == null);
    if (bytes) |data| try fs.write(path, 0, data);
}

/// Populate a caller-owned zeroed GPT partition with the boot payloads.
pub fn formatEfi(part: []u8, efi_name: []const u8, efi: []const u8, conf: []const u8, kernel: []const u8, initrd: ?[]const u8) !void {
    try @import("subsystems/vfs/vfat.zig").validate(efi_name);
    var buffer = Buffer.borrow(part);
    var fs: Driver = undefined;
    try fs.format(buffer.device(), .fat32);
    defer fs.deinit();
    try install(&fs, "EFI", null);
    try install(&fs, "EFI/BOOT", null);
    try install(&fs, "boot", null);
    var path: [160]u8 = undefined;
    try install(&fs, try std.fmt.bufPrint(&path, "EFI/BOOT/{s}", .{efi_name}), efi);
    try install(&fs, "limine.conf", conf);
    try install(&fs, "boot/cater.elf", kernel);
    if (initrd) |data| try install(&fs, "boot/initrd.tar", data);
}

/// Exercise the on-disk name and data lookup independently of the writer.
pub fn readEfi(allocator: mem.Allocator, part: []u8, path: []const u8, dst: []u8) !usize {
    var buffer = Buffer.borrow(part);
    var storage = try Storage.open(allocator, buffer.device());
    defer storage.deinit();
    var fs: Driver = undefined;
    try fs.mount(&storage);
    defer fs.deinit();
    var buf: [256]u8 = undefined;
    return fs.read(try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ fs.prefix(), path }, 0), 0, dst);
}

/// Build an unpartitioned volume and reserve the log outside its boot record.
pub fn create(io: Io, allocator: mem.Allocator, path: []const u8, family: Family) !void {
    var out = try Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = false });
    defer out.deinit(io);
    const sectors = length(family);
    var buffer = try Buffer.init(allocator, (sectors + journal.tail_sectors) * 512);
    defer buffer.deinit();
    var home = buffer.device();
    home.sectors = sectors;
    {
        var fs: Driver = undefined;
        try fs.format(home, family);
        defer fs.deinit();
    }
    try Storage.protect(buffer.device());
    try out.file.writePositionalAll(io, mem.sliceAsBytes(buffer.data), 0);
    try out.file.sync(io);
    try out.link(io);
}

/// Check the mounted family and whether an offline disk needs replay.
pub const Report = struct {
    family: Family,
    protected: bool,
    pending: bool,
    free_clusters: u32,
    sectors: u32,
};

fn preview(io: Io, allocator: mem.Allocator, file: Io.File, host: *Host) !*Volume {
    const size = try file.length(io);
    if (size == 0 or size % 512 != 0) return error.InvalidVolume;
    host.* = .{ .file = file, .io = io, .readonly = true };
    return Volume.inspect(allocator, host.device(size));
}

/// Read a projected namespace without acknowledging or applying its log.
pub fn check(io: Io, allocator: mem.Allocator, path: []const u8) !Report {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var host: Host = undefined;
    const volume = try preview(io, allocator, file, &host);
    defer volume.deinit();
    return .{
        .family = volume.fs.family,
        .protected = volume.storage.tail != null,
        .pending = volume.recovery != .clean,
        .free_clusters = volume.free,
        .sectors = volume.storage.sectors,
    };
}

/// Import or export a stopped volume. New output includes only validated
/// projected data and, if requested, a fresh empty recovery tail.
pub fn copy(io: Io, allocator: mem.Allocator, source: []const u8, path: []const u8, protected: bool, family: ?Family) !void {
    const cwd = Io.Dir.cwd();
    const file = try cwd.openFile(io, source, .{});
    defer file.close(io);
    var input: Host = undefined;
    const v = try preview(io, allocator, file, &input);
    defer v.deinit();
    if (family) |expected| if (v.fs.family != expected) return error.WrongFilesystem;
    const home = v.storage.view();
    if (protected and home.sectors % 8 != 0) return error.InvalidVolume;
    if (protected and v.fs.family == .fat32) {
        const report = try audit.inspectProjected(allocator, home);
        if (report.status != .clean) return error.InvalidVolume;
    }
    var output = try cwd.createFileAtomic(io, path, .{ .make_path = true, .replace = false });
    defer output.deinit(io);
    const sectors = home.sectors + if (protected) @as(u64, journal.tail_sectors) else 0;
    try output.file.setLength(io, sectors * 512);
    const scratch = try allocator.alloc(u8, 65536);
    defer allocator.free(scratch);
    var first: usize = 0;
    while (first < home.sectors) {
        const count = @min(home.sectors - first, scratch.len / 512);
        const buf = scratch[0 .. count * 512];
        if (try file.readPositionalAll(io, buf, first * 512) != buf.len) return error.ImageChanged;
        v.storage.overlay(first, buf);
        try output.file.writePositionalAll(io, buf, first * 512);
        first += count;
    }
    if (protected) {
        var dest: Host = .{ .file = output.file, .io = io, .readonly = false };
        try v.storage.initializeCopy(dest.device(sectors * 512));
    } else try output.file.sync(io);
    try output.link(io);
}

fn invalid(sectors: u64, problem: []const u8) audit.Report {
    return .{ .family = null, .sectors = sectors, .status = .corrupt, .problem = problem, .location = .{ .sector = 0 } };
}

/// Inspect a private offline snapshot through the guest's read-only projection.
/// Preserve precise FAT32 sector and slot coordinates for damaged structures.
pub fn inspectSnapshot(allocator: mem.Allocator, bytes: []u8) !audit.Report {
    if (bytes.len == 0 or bytes.len % 512 != 0) return audit.inspectImage(allocator, bytes);
    if (mem.eql(u8, bytes[82..90], "FAT32   ")) return audit.inspectImage(allocator, bytes);
    var buf = Buffer.borrow(bytes);
    const disk = buf.device();
    const v = Volume.inspect(allocator, disk) catch |err| switch (err) {
        error.OutOfMemory, error.Busy => return err,
        else => return invalid(disk.sectors, @errorName(err)),
    };
    defer v.deinit();
    var report: audit.Report = .{
        .sectors = disk.sectors,
        .family = v.fs.family,
        .status = if (v.recovery == .clean) .clean else .replay,
        .fat_sectors = v.fs.fat_sectors,
        .free_clusters = v.free,
        .used_clusters = v.fs.clusters - v.free,
    };
    var it = v.dirs.first;
    while (it) |n| : (it = n.next) {
        const dir: *@import("subsystems/vfs/fat_volume.zig").Directory = @fieldParentPtr("node", n);
        report.directories += 1;
        for (dir.records.items) |r| {
            if (r.subdir == null) {
                report.files += 1;
                report.bytes += r.size();
            }
            if (r.long_name) report.long_names += 1;
        }
    }
    return report;
}
