//! Host layer 3 block device for fresh images. Formatters can read their previous
//! writes before the finished bytes are copied to a write-only atomic file.
//! One host task owns the buffer from initialization through publication.

const std = @import("std");
const block = @import("disk_formats").block;
const Sector = block.Sector;
const Buffer = @This();

data: []Sector,
allocator: ?std.mem.Allocator,

/// Allocate the zeroed backing store for a fresh volume.
pub fn init(allocator: std.mem.Allocator, bytes: usize) !Buffer {
    if (bytes % @sizeOf(Sector) != 0) return error.InvalidVolume;
    const data = try allocator.alloc(Sector, bytes / @sizeOf(Sector));
    @memset(data, @splat(0));
    return .{ .data = data, .allocator = allocator };
}

/// Borrow a sector-aligned range inside a caller-owned partition image.
pub fn borrow(bytes: []u8) Buffer {
    return .{ .data = std.mem.bytesAsSlice(Sector, bytes), .allocator = null };
}

/// Release storage after the last operation.
pub fn deinit(self: *Buffer) void {
    if (self.allocator) |alloc| alloc.free(self.data);
}

/// Borrow a device with a sector limit enforced by the common driver API.
pub fn device(self: *Buffer) block.Device {
    return .{ .context = self, .sectors = self.data.len, .ops = &.{ .read = read, .writer = .{ .write = write, .flush = flush } } };
}

fn read(ctx: *anyopaque, lba: u64, dst: *Sector) block.Error!void {
    const self: *Buffer = @ptrCast(@alignCast(ctx));
    dst.* = self.data[lba];
}

fn write(ctx: *anyopaque, lba: u64, src: *const Sector) block.Error!void {
    const self: *Buffer = @ptrCast(@alignCast(ctx));
    self.data[lba] = src.*;
}

fn flush(_: *anyopaque) block.Error!void {}
