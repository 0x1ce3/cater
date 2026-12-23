//! Host layer for the lwext4 formatter and offline volume audit. Only new
//! files may be written. A caller must stop QEMU before reading its disk.

const std = @import("std");
const Io = std.Io;
const block = @import("drivers/block/device.zig");
const ext = @import("subsystems/vfs/lwext4.zig");
const journal = @import("subsystems/vfs/ext_journal.zig");
/// Supported filesystem options for private fixtures.
pub const Family = ext.Family;

const tail_bytes = journal.tail_sectors * @sizeOf(block.Sector);
const image_size = 32 * 1024 * 1024;

/// Borrowed file adapter used by offline checks and isolated boot fixtures.
pub const Host = struct {
    file: Io.File,
    io: Io,
    readonly: bool,

    /// Borrow this adapter for the declared byte range.
    pub fn device(self: *Host, size: u64) block.Device {
        return .{ .context = self, .sectors = size / 512, .ops = &.{ .read = read, .write = write, .flush = flush } };
    }

    fn read(ptr: *anyopaque, lba: u64, dst: *block.Sector) block.Error!void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        const n = self.file.readPositionalAll(self.io, dst, lba * 512) catch return error.IoError;
        if (n != dst.len) return error.IoError;
    }

    fn write(ptr: *anyopaque, lba: u64, src: *const block.Sector) block.Error!void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        if (self.readonly) return error.IoError;
        self.file.writePositionalAll(self.io, src, lba * 512) catch return error.IoError;
    }

    fn flush(ptr: *anyopaque) block.Error!void {
        const self: *Host = @ptrCast(@alignCast(ptr));
        self.file.sync(self.io) catch return error.IoError;
    }
};

/// Format a fresh volume or copy a verified external image for a guest
/// test. Atomic publication rejects every existing file, including a link.
pub fn create(io: Io, allocator: std.mem.Allocator, path: []const u8, seed: ?[]const u8, family: Family) !void {
    return publish(io, allocator, path, seed, true, family);
}

fn publish(io: Io, allocator: std.mem.Allocator, path: []const u8, seed: ?[]const u8, protected: bool, family: ?Family) !void {
    const cwd = Io.Dir.cwd();
    var output = try cwd.createFileAtomic(io, path, .{ .make_path = true, .replace = false });
    defer output.deinit(io);
    var host: Host = .{ .file = output.file, .io = io, .readonly = false };
    var scratch: [ext.block_size]u8 = undefined;
    if (seed) |src| {
        const input = try cwd.openFile(io, src, .{});
        defer input.close(io);
        var source: Host = .{ .file = input, .io = io, .readonly = true };
        const len = try input.length(io);
        if (len % ext.block_size != 0) return error.InvalidVolume;
        const info = try ext.Volume.inspect(allocator, source.device(len));
        if (family != null and family.? != info.family) return error.WrongFilesystem;
        const total = @as(u64, info.blocks) * ext.block_size + @as(u64, if (protected) tail_bytes else 0);
        try output.file.setLength(io, total);
        try ext.Volume.copyTo(allocator, source.device(len), host.device(total), &scratch);
    } else {
        try output.file.setLength(io, image_size + tail_bytes);
        var uuid: [16]u8 = undefined;
        io.random(&uuid);
        uuid[6] = (uuid[6] & 0x0f) | 0x40;
        uuid[8] = (uuid[8] & 0x3f) | 0x80;
        var image = try @import("drivers/block/memory.zig").init(allocator, image_size);
        defer image.deinit();
        try ext.format(image.device(), family.?, uuid);
        _ = try ext.Volume.inspect(allocator, image.device());
        try output.file.writePositionalAll(io, std.mem.sliceAsBytes(image.data), 0);
        try journal.Log.initialize(host.device(image_size + tail_bytes), image_size / ext.block_size, uuid);
    }
    try output.link(io);
}

/// Verify the projected allocation and directory graph without modifying
/// the source. An interactive kernel will replay a validated pending log.
pub fn check(io: Io, allocator: std.mem.Allocator, path: []const u8) !ext.Report {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const len = try file.length(io);
    if (len % ext.block_size != 0) return error.InvalidVolume;
    var host: Host = .{ .file = file, .io = io, .readonly = true };
    const report = try ext.Volume.inspect(allocator, host.device(len));
    const state: []const u8 = if (report.pending != 0) "replay required" else "clean";
    std.debug.print("[ext2check] {s} {s} blocks={d} inodes={d} block_size={d} recovery={s} pending={d}\n", .{
        state, @tagName(report.family), report.blocks * (ext.block_size / report.unit), report.inodes, report.unit, if (report.protected) @as([]const u8, "redo") else "offline", report.pending,
    });
    return report;
}

/// Require fully checkpointed home blocks after a normal shutdown.
pub fn inspect(io: Io, allocator: std.mem.Allocator, path: []const u8) !void {
    if ((try check(io, allocator, path)).pending != 0) return error.RecoveryRequired;
}

/// Create a protected image, copy a verified projection, or inspect offline.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if ((args.len == 3 or args.len == 4) and std.mem.eql(u8, args[1], "--create")) {
        const family: Family = if (args.len == 3) .ext2 else std.meta.stringToEnum(Family, args[2]) orelse return error.InvalidArguments;
        try create(init.io, init.gpa, args[args.len - 1], null, family);
        return inspect(init.io, init.gpa, args[args.len - 1]);
    }
    if (args.len == 4) {
        const protect = std.mem.eql(u8, args[1], "--protect");
        if (protect or std.mem.eql(u8, args[1], "--export")) {
            try publish(init.io, init.gpa, args[3], args[2], protect, null);
            return inspect(init.io, init.gpa, args[3]);
        }
    }
    if (args.len != 2) {
        std.debug.print("usage: ext2check IMAGE | --create [ext2|ext3|ext4] NEW | --protect SOURCE NEW | --export SOURCE NEW\n", .{});
        return error.InvalidArguments;
    }
    try inspect(init.io, init.gpa, args[1]);
}
