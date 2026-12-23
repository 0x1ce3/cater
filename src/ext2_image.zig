//! Host layer for the ext2 formatter and offline volume audit. Only new
//! files may be written. A caller must stop QEMU before reading its disk.

const std = @import("std");
const Io = std.Io;
const block = @import("drivers/block/device.zig");
const ext = @import("subsystems/vfs/ext2.zig");
const image_size = 32 * 1024 * 1024;

const Host = struct {
    file: Io.File,
    io: Io,
    readonly: bool,

    fn device(self: *Host, size: u64) block.Device {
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
pub fn create(io: Io, allocator: std.mem.Allocator, path: []const u8, seed: ?[]const u8) !void {
    const cwd = Io.Dir.cwd();
    var output = try cwd.createFileAtomic(io, path, .{ .make_path = true, .replace = false });
    defer output.deinit(io);
    if (seed) |src| {
        try inspect(io, allocator, src);
        const input = try cwd.openFile(io, src, .{});
        defer input.close(io);
        const size = try input.length(io);
        if (size > 128 * 1024 * 1024) return error.InvalidVolume;
        var buf: [64 * 1024]u8 = undefined;
        var off: u64 = 0;
        while (off < size) {
            const chunk = buf[0..@min(size - off, buf.len)];
            if (try input.readPositionalAll(io, chunk, off) != chunk.len) return error.InvalidVolume;
            try output.file.writePositionalAll(io, chunk, off);
            off += chunk.len;
        }
        try output.file.sync(io);
    } else {
        try output.file.setLength(io, image_size);
        var host: Host = .{ .file = output.file, .io = io, .readonly = false };
        var scratch: [ext.block_size]u8 = undefined;
        var uuid: [16]u8 = undefined;
        io.random(&uuid);
        uuid[6] = (uuid[6] & 0x0f) | 0x40;
        uuid[8] = (uuid[8] & 0x3f) | 0x80;
        try ext.format(host.device(image_size), &scratch, uuid);
    }
    try output.link(io);
}

/// Verify the allocation and directory graph without opening for writes.
pub fn inspect(io: Io, allocator: std.mem.Allocator, path: []const u8) !void {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const len = try file.length(io);
    if (len % ext.block_size != 0) return error.InvalidVolume;
    var host: Host = .{ .file = file, .io = io, .readonly = true };
    const vol = try ext.Volume.mount(allocator, host.device(len));
    defer vol.deinit();
    std.debug.print("[ext2check] clean blocks={d} inodes={d} block_size={d}\n", .{ vol.blocks, vol.count, ext.block_size });
}

/// Create an explicitly named new volume or check an existing offline one.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 3 and std.mem.eql(u8, args[1], "--create")) {
        try create(init.io, init.gpa, args[2], null);
        return inspect(init.io, init.gpa, args[2]);
    }
    if (args.len != 2) {
        std.debug.print("usage: ext2check [--create] IMAGE\n", .{});
        return error.InvalidArguments;
    }
    try inspect(init.io, init.gpa, args[1]);
}
