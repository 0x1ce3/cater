//! Layer 3 transactional sector adapter for FatFs. The volume lock serializes
//! staging and device flushes. All image formats use the same block redo log.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const redo = @import("block_journal.zig");
const Error = @import("vnode.zig").VfsError;
const Sector = block.Sector;
const Allocator = std.mem.Allocator;
const Storage = @This();
const mem = std.mem;

allocator: Allocator,
disk: block.Device,
sectors: u32,
tail: ?redo.Log = null,
recovery: Recovery = .clean,
mirror_info: bool = false,
staged: u32 = 0,
fault: ?Error = null,
writing: bool = false,
cache: []?*redo.Page = &.{},
head: ?*redo.Page = null,

/// Status captured on open, before applying any projected writes.
pub const Recovery = enum { clean, replay };

extern fn cater_fat_geometry(*const Sector, *u32) u64;

fn identity(sectors: u64, serial: u32) [16]u8 {
    var uuid: [16]u8 = undefined;
    @memcpy(uuid[0..4], "FAT1");
    mem.writeInt(u64, uuid[4..12], sectors, .little);
    mem.writeInt(u32, uuid[12..16], serial, .little);
    return uuid;
}

/// Reserve a recovery tail on a newly formatted image only.
pub fn protect(disk: block.Device) !void {
    return initializeFrom(disk, disk);
}

/// Initialize an empty log for a new writable copy of a validated volume.
pub fn initializeCopy(self: *Storage, dest: block.Device) !void {
    try initializeFrom(self.view(), dest);
}

fn initializeFrom(source: block.Device, disk: block.Device) !void {
    var boot: Sector = undefined;
    try source.read(0, &boot);
    var serial: u32 = undefined;
    const n = cater_fat_geometry(&boot, &serial);
    if (n % 8 != 0 or n + redo.tail_sectors != disk.sectors) return error.InvalidVolume;
    try redo.Log.initialize(disk, @intCast(n / 8), identity(n, serial));
}

/// Discover the recovery scheme. Never guess that unused sectors are writable.
pub fn open(allocator: Allocator, disk: block.Device) Error!Storage {
    var boot: Sector = undefined;
    try disk.read(0, &boot);
    var serial: u32 = undefined;
    const n = cater_fat_geometry(&boot, &serial);
    if (n == 0 or n > disk.sectors or n > std.math.maxInt(u32)) return error.NotSupported;
    var self: Storage = .{ .allocator = allocator, .disk = disk, .sectors = @intCast(n) };
    errdefer self.deinit();
    self.mirror_info = mem.eql(u8, boot[82..90], "FAT32   ") and mem.readInt(u16, boot[48..50], .little) == 1 and mem.readInt(u16, boot[50..52], .little) == 6;
    if (n > 2 * 1024 * 1024) return error.NotSupported;
    const cache = try allocator.alloc(?*redo.Page, (n + 7) / 8);
    @memset(cache, null);
    self.cache = cache;
    if (disk.sectors != n) {
        if (n % 8 != 0) return error.NotSupported;
        const log = redo.Log.open(disk, @intCast(n / 8), identity(n, serial)) catch return error.IoError;
        self.tail = log;
        log.project(disk, allocator, cache, &self.head) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.IoError;
        if (cache[0]) |page| {
            // The exFAT usage percentage can be part of a committed edit.
            // No transaction may change volume geometry or log identity.
            if (mem.eql(u8, boot[3..11], "EXFAT   ")) boot[112] = page.data[112];
            if (!mem.eql(u8, page.data[0..512], &boot)) return error.IoError;
        }
        if (log.pending != 0) self.recovery = .replay;
    }
    return self;
}

/// Overlay validated replay pages onto a sector-aligned read from the home area.
pub fn overlay(self: *const Storage, first: usize, bytes: []u8) void {
    const parts = mem.bytesAsSlice(Sector, bytes);
    for (parts, first..) |*out, n| {
        if (self.cache[n / 8]) |page| out.* = page.data[(n % 8) * 512 ..][0..512].*;
    }
}

/// Restrict the visible device to the projected home sectors.
pub fn view(self: *Storage) block.Device {
    return .{ .context = self, .sectors = self.sectors, .ops = &.{ .read = readView, .write = rejectWrite, .flush = rejectFlush } };
}

fn readView(ctx: *anyopaque, n: u64, part: *Sector) block.Error!void {
    const self: *Storage = @ptrCast(@alignCast(ctx));
    self.transfer(@intCast(n), part, false) catch return error.IoError;
}
fn rejectWrite(_: *anyopaque, _: u64, _: *const Sector) block.Error!void {
    return error.IoError;
}
fn rejectFlush(_: *anyopaque) block.Error!void {
    return error.IoError;
}

/// Replay a validated projection only after the library has loaded its tree.
pub fn recover(self: *Storage) Error!void {
    if (self.tail) |log| if (log.pending != 0) try log.apply(self.disk, self.head);
    self.finish();
}

/// Discard uncommitted writes and release metadata after the last vnode.
pub fn deinit(self: *Storage) void {
    self.finish();
    self.allocator.free(self.cache);
}

/// Restore a consistent sector view after a failed operation.
pub fn finish(self: *Storage) void {
    self.staged = 0;
    self.writing = false;
    self.fault = null;
    while (self.head) |p| {
        self.head = p.next;
        self.cache[p.index] = null;
        self.allocator.destroy(p);
    }
}

/// Publish all FatFs metadata and data for one VFS edit.
pub fn commit(self: *Storage) Error!void {
    if (self.fault) |err| return err;
    if (self.tail) |log| {
        try log.commit(self.disk, self.head);
    } else {
        // Externally formatted disks have no reserved log. Only project
        // completed library calls. Flush before returning to the VFS.
        var ptr = self.head;
        while (ptr) |p| : (ptr = p.next) {
            for (0..8) |i| {
                const lba = p.index * 8 + i;
                if (lba < self.sectors) try self.disk.write(lba, p.data[i * 512 ..][0..512]);
            }
        }
        try self.disk.flush();
    }
    self.finish();
}

fn transfer(self: *Storage, n: u32, buf: *Sector, write: bool) Error!void {
    if (write and !self.writing) return error.IoError;
    const index = n / 8;
    const off = n % 8 * 512;
    if (self.cache[index]) |p| {
        if (write) p.data[off..][0..512].* = buf.* else buf.* = p.data[off..][0..512].*;
    } else if (!write) {
        try self.disk.read(n, buf);
    } else {
        if (self.staged >= redo.capacity) return error.NoSpace;
        const p = try self.allocator.create(redo.Page);
        self.staged += 1;
        p.* = .{ .next = self.head, .index = index, .dirty = true };
        self.cache[index] = p;
        self.head = p;
        for (0..8) |i| {
            const lba = index * 8 + i;
            if (lba < self.sectors) try self.disk.read(lba, p.data[i * 512 ..][0..512]);
        }
        p.data[off..][0..512].* = buf.*;
    }
}

/// The library callback cannot propagate allocation errors directly.
pub fn io(self: *Storage, first: u32, buffers: []Sector, write: bool) bool {
    if (self.fault != null or first >= self.sectors or buffers.len > self.sectors - first) return false;
    for (buffers, 0..) |*buf, i| {
        const sector = first + @as(u32, @intCast(i));
        if (write and sector == 1 and self.mirror_info) {
            // FatFs only refreshes the primary FSInfo. Publish both together.
            self.transfer(7, buf, true) catch |err| {
                self.fault = err;
                return false;
            };
        }
        self.transfer(sector, buf, write) catch |err| {
            self.fault = err;
            return false;
        };
    }
    return true;
}
