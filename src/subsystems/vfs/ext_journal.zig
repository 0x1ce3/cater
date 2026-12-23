//! Layer 3 block transactions for ext volumes. The volume mutex covers staging,
//! publication and replay. The device must provide atomic 512-byte writes
//! and durable flushes. No home block changes before durable publication.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Device = block.Device;
const Sector = block.Sector;
const mem = std.mem;
const Crc = std.hash.Crc32;
const magic = "CTR2LOG1";
const checksum = 508;
const sectors = 8;
const table_size = 16;
const per_sector = @sizeOf(Sector) / 4;
// The largest guest transfer is 4096 bytes. The tail also covers index
// reclamation for a whole group and multi-block directory updates.
const capacity = 1152;

/// Extra sectors outside the filesystem block count. Linux sees a normal ext volume.
pub const tail_sectors = table_size + capacity * sectors;
/// A staging unit covers one to four filesystem blocks.
pub const Block = [sectors * @sizeOf(Sector)]u8;
/// A cached block remains private until the owning operation commits.
pub const Page = struct {
    next: ?*Page,
    index: u32,
    dirty: bool = false,
    data: Block = undefined,
};

fn put(buf: *Sector, off: usize, value: u32) void {
    mem.writeInt(u32, buf[off..][0..4], value, .little);
}

fn get(buf: *const Sector, off: usize) u32 {
    return mem.readInt(u32, buf[off..][0..4], .little);
}

/// Transfer a block at a sector-aligned position in either region.
pub fn transfer(disk: Device, first: u64, buf: *Block, write: bool) block.Error!void {
    for (0..sectors) |i| {
        const piece = buf[i * 512 ..][0..512];
        if (write) try disk.write(first + i, piece) else try disk.read(first + i, piece);
    }
}

/// On-disk state validated against the superblock before reading payloads.
pub const Log = struct {
    base: u64,
    uuid: [16]u8,
    protected: bool,
    pending: u32 = 0,
    digest: u32 = 0,

    fn publish(self: Log, disk: Device, count: u32, digest: u32) !void {
        var header: Sector = @splat(0);
        @memcpy(header[0..8], magic);
        @memcpy(header[8..24], &self.uuid);
        put(&header, 24, @intCast(self.base / sectors));
        put(&header, 28, count);
        put(&header, 32, digest);
        put(&header, checksum, Crc.hash(header[0..checksum]));
        try disk.write(self.base, &header);
        try disk.flush();
    }

    /// Initialize only the reserved tail of a freshly created output image.
    pub fn initialize(disk: Device, blocks: u32, uuid: [16]u8) !void {
        const log: Log = .{ .base = @as(u64, blocks) * sectors, .uuid = uuid, .protected = true };
        if (disk.sectors != log.base + tail_sectors) return error.InvalidVolume;
        try log.publish(disk, 0, 0);
    }

    /// Legacy disks end at the last filesystem block. Never guess that trailing
    /// bytes on an external disk are available as scratch space.
    pub fn open(disk: Device, blocks: u32, uuid: [16]u8) !Log {
        const base = @as(u64, blocks) * sectors;
        var log: Log = .{ .base = base, .uuid = uuid, .protected = disk.sectors != base };
        if (!log.protected) return log;
        if (disk.sectors != base + tail_sectors) return error.InvalidVolume;
        var header: Sector = undefined;
        try disk.read(base, &header);
        if (!mem.eql(u8, header[0..8], magic) or !mem.eql(u8, header[8..24], &uuid) or
            get(&header, 24) != blocks or get(&header, checksum) != Crc.hash(header[0..checksum]))
            return error.InvalidVolume;
        log.pending = get(&header, 28);
        log.digest = get(&header, 32);
        if (log.pending > capacity or (log.pending == 0 and log.digest != 0)) return error.InvalidVolume;
        return log;
    }

    /// Load all images into the ordinary cache. The caller owns even a
    /// partially loaded list and must audit the projected graph before replay.
    pub fn project(self: Log, disk: Device, allocator: mem.Allocator, cache: []?*Page, head: *?*Page) !void {
        if (self.pending == 0) return;
        var crc = Crc.init();
        var ids: Sector = undefined;
        for (0..self.pending) |i| {
            if (i % per_sector == 0) try disk.read(self.base + 1 + i / per_sector, &ids);
            const off = (i % per_sector) * 4;
            const id = get(&ids, off);
            if (id >= cache.len or cache[id] != null) return error.InvalidVolume;
            const p = try allocator.create(Page);
            p.* = .{ .index = id, .next = head.*, .dirty = true };
            head.* = p;
            cache[id] = p;
            try transfer(disk, self.base + table_size + i * sectors, &p.data, false);
            crc.update(ids[off..][0..4]);
            crc.update(&p.data);
        }
        if (crc.final() != self.digest) return error.InvalidVolume;
    }

    // Legacy media cannot store redo images. Keep the valid bit
    // clear across every home write so a crash requires an offline check.
    fn markRaw(disk: Device, clean: bool) !void {
        var sb: Sector = undefined;
        try disk.read(2, &sb);
        mem.writeInt(u16, sb[58..60], @intFromBool(clean), .little);
        try disk.write(2, &sb);
        try disk.flush();
    }

    /// Replay is idempotent until all home blocks have reached stable storage.
    pub fn apply(self: Log, disk: Device, head: ?*Page) !void {
        var ptr = head;
        while (ptr) |p| : (ptr = p.next) {
            if (!p.dirty) continue;
            if (!self.protected and p.index == 0) {
                const state = p.data[1024 + 58 ..][0..2].*;
                defer p.data[1024 + 58 ..][0..2].* = state;
                @memset(p.data[1024 + 58 ..][0..2], 0);
                try transfer(disk, 0, &p.data, true);
            } else try transfer(disk, @as(u64, p.index) * sectors, &p.data, true);
        }
        try disk.flush();
        if (self.protected) try self.publish(disk, 0, 0) else try markRaw(disk, true);
    }

    /// Data and destination numbers reach disk before the single-sector
    /// commit record. The next transaction can reuse the tail only after
    /// the empty record has also passed a barrier.
    pub fn commit(self: Log, disk: Device, head: ?*Page) !void {
        var ptr = head;
        var count: u32 = 0;
        while (ptr) |p| : (ptr = p.next) {
            if (p.dirty) count += 1;
        }
        if (count == 0) return;
        if (!self.protected) {
            try markRaw(disk, false);
            return self.apply(disk, head);
        }
        if (count > capacity) return error.NoSpace;
        var crc = Crc.init();
        var ids: Sector = @splat(0);
        var i: usize = 0;
        ptr = head;
        while (ptr) |p| : (ptr = p.next) {
            if (!p.dirty) continue;
            const off = (i % per_sector) * 4;
            put(&ids, off, p.index);
            crc.update(ids[off..][0..4]);
            crc.update(&p.data);
            try transfer(disk, self.base + table_size + i * sectors, &p.data, true);
            if ((i + 1) % per_sector == 0 or i + 1 == count)
                try disk.write(self.base + 1 + i / per_sector, &ids);
            i += 1;
        }
        try disk.flush();
        try self.publish(disk, count, crc.final());
        try self.apply(disk, head);
    }
};
