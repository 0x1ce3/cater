//! Host entry point for layer 3 disk tools. Both codecs use the same
//! sector interface and each caller owns a separate offline device.

/// Persistent disk discovery for interactive runs and offline checks.
pub const paths = @import("paths.zig");
/// FatFs formatting and boot partition support.
pub const images = @import("fat.zig");
/// Read-only host snapshots of stopped disks.
pub const inspect = @import("inspect.zig");
/// FAT32 integrity and replay inspection.
pub const fat = @import("disk_formats").audit;
/// ext formatting and allocation checks.
pub const ext = @import("ext.zig");

comptime {
    _ = @import("disk_formats").fatfs;
}

const std = @import("std");
const block = @import("disk_formats").block;
const codec = @import("disk_formats").ext;

// Only the private two-boot fixture can select this adapter. A real
// commit publishes its redo header, writes part of the first home block,
// then loses the device. The next boot must perform the replay itself.
const Interrupted = struct {
    disk: block.Device,
    first_log_sector: u64,
    home_writes: usize = 0,

    fn read(ctx: *anyopaque, lba: u64, bytes: *block.Sector) block.Error!void {
        const self: *Interrupted = @ptrCast(@alignCast(ctx));
        try self.disk.read(lba, bytes);
    }

    fn write(ctx: *anyopaque, lba: u64, bytes: *const block.Sector) block.Error!void {
        const self: *Interrupted = @ptrCast(@alignCast(ctx));
        if (lba < self.first_log_sector) {
            if (self.home_writes == 3) return error.IoError;
            self.home_writes += 1;
        }
        try self.disk.write(lba, bytes);
    }

    fn flush(ctx: *anyopaque) block.Error!void {
        const self: *Interrupted = @ptrCast(@alignCast(ctx));
        try self.disk.flush();
    }
};

/// Interrupt a real transaction on a stopped test disk between normal boots.
pub fn interruptExt(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var host: @import("file.zig") = .{ .file = file, .io = io, .readonly = false };
    const disk = host.device(try file.length(io));
    const before = try codec.Volume.inspect(allocator, disk);
    if (!before.protected or before.pending != 0) return error.WrongDisk;
    var state: Interrupted = .{ .disk = disk, .first_log_sector = @as(u64, before.blocks) * 8 };
    const v = try codec.Volume.mount(allocator, .{
        .context = &state,
        .sectors = disk.sectors,
        .ops = &.{ .read = Interrupted.read, .writer = .{ .write = Interrupted.write, .flush = Interrupted.flush } },
    });
    defer v.deinit();
    const now = (try v.stat(codec.root)).modify;
    const id = try v.create(codec.root, "recovered", .file, 0o600, "", now);
    try v.write(id, 0, "durable after replay\n", now);
    if (v.commit()) |_| return error.MissedInterruption else |err| {
        if (err != error.IoError or state.home_writes != 3) return err;
    }
    try disk.flush();
    if ((try codec.Volume.inspect(allocator, disk)).pending == 0) return error.MissingCommit;
    std.debug.print("[qemu_runner] interrupted ext after three home sectors\n", .{});
}

/// Publish two real FatFs home pages to the recovery area before simulating
/// a power cut. Damage both home sectors only on this private fixture.
pub fn interruptFat(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    var host: @import("file.zig") = .{ .file = file, .io = io, .readonly = false };
    const disk = host.device(try file.length(io));
    const Storage = @import("disk_formats").storage;
    var state: Interrupted = .{ .disk = disk, .first_log_sector = 0 };
    var stage = try Storage.open(allocator, .{
        .context = &state,
        .sectors = disk.sectors,
        .ops = &.{ .read = Interrupted.read, .writer = .{ .write = Interrupted.write, .flush = Interrupted.flush } },
    });
    defer stage.deinit();
    if (stage.tail == null or stage.recovery != .clean) return error.WrongDisk;
    state.first_log_sector = stage.sectors;
    var driver: @import("disk_formats").fatfs = undefined;
    try driver.mount(&stage);
    defer driver.deinit();
    const locations = driver.metadata();
    stage.writing = true;
    for (locations) |lba| {
        var sector: [1]block.Sector = undefined;
        try disk.read(lba, &sector[0]);
        if (lba == 0 or !stage.io(lba, &sector, true)) return error.BadTestVolume;
    }
    if (stage.commit()) |_| return error.MissedInterruption else |err| {
        if (err != error.IoError or state.home_writes != 3) return err;
    }
    const blank: block.Sector = @splat(0);
    for (locations) |lba| try disk.write(lba, &blank);
    try disk.flush();
    std.debug.print("[qemu_runner] interrupted {s} after three home sectors\n", .{driver.family.label()});
}
