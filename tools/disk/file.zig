//! Host-only block adapter for Layer 3 disk tools. The caller owns the
//! file and ensures exclusive access through the last device operation.

const Io = @import("std").Io;
const block = @import("disk_formats").block;
const Host = @This();

file: Io.File,
io: Io,
readonly: bool,

/// Borrow this adapter for the declared byte range.
pub fn device(self: *Host, size: u64) block.Device {
    return .{
        .context = self,
        .sectors = size / 512,
        .ops = if (self.readonly) &.{ .read = read } else &.{
            .read = read,
            .writer = .{ .write = write, .flush = flush },
        },
    };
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
