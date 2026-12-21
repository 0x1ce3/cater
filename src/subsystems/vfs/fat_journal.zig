//! Layer 3 recovery for Cater data disks with atomic 512-byte sector writes.
//! The volume mutex serializes updates. Sectors 0..7 hold the BPB and FSInfo
//! copies. Sector 8 selects a FAT copy and sectors 9..31 hold redo images.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Sector = block.Sector;
const Device = block.Device;
const mem = std.mem;
const Crc = std.hash.Crc32;
const header_lba = 8;
const fat_start = 32;
const capacity = fat_start - header_lba - 1;
const magic = "CATERJ01";
const prepare = 1;
const committed = 2;
const bitmap = 32;
const destinations = bitmap + 128;
const checksum = 508;

/// Tracks every changed sector of a single FAT, including fragmented chains.
pub const Dirty = std.bit_set.Static(1024);

fn get(buf: *const Sector, index: usize) u32 {
    return mem.readInt(u32, buf[index..][0..4], .little);
}

fn put(buf: *Sector, index: usize, value: u32) void {
    mem.writeInt(u32, buf[index..][0..4], value, .little);
}

fn selected(buf: *const Sector, i: usize) bool {
    return buf[bitmap + i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
}

fn publish(disk: Device, buf: *Sector, state: u8, digest: u32) !void {
    buf[8] = state;
    put(buf, 20, digest);
    put(buf, checksum, Crc.hash(buf[0..checksum]));
    try disk.write(header_lba, buf);
    try disk.flush();
}

/// The single transaction belongs to the cached volume. Only previously
/// reachable data needs a redo slot. Newly allocated blocks stay unreachable
/// until the commit barrier, even for a large sparse extension.
pub const Journal = struct {
    header: Sector = @splat(0),
    // The volume mutex covers staging, validation and replay. Reuse one
    // sector across these phases, including file writeback on thread exit.
    scratch: Sector = undefined,

    /// Save the final version of a directory or existing data sector.
    pub fn stage(self: *Journal, disk: Device, lba: u32, bytes: *const Sector) !void {
        const buf = &self.header;
        var i: usize = 0;
        while (i < buf[9] and get(buf, destinations + i * 4) != lba) : (i += 1) {}
        if (i == capacity) return error.IoError;
        if (i == buf[9]) buf[9] += 1;
        put(buf, destinations + i * 4, lba);
        put(buf, destinations + capacity * 4 + i * 4, Crc.hash(bytes));
        try disk.write(header_lba + 1 + i, bytes);
    }

    /// Keep FAT 1 authoritative until all changed FAT 2 sectors and redo
    /// images are durable. A single sector transition then selects FAT 2.
    pub fn commit(self: *Journal, disk: Device, fat: []const Sector, dirty: *Dirty) !void {
        const buf = &self.header;
        @memcpy(buf[0..8], magic);
        put(buf, 12, @intCast(fat.len));
        put(buf, 16, @intCast(disk.sectors));
        var old = Crc.init();
        var new = Crc.init();
        var it = dirty.iterator(.{});
        while (it.next()) |i| {
            try disk.read(fat_start + i, &self.scratch);
            old.update(&self.scratch);
            new.update(&fat[i]);
            buf[bitmap + i / 8] |= @as(u8, 1) << @intCast(i % 8);
        }
        if (dirty.count() != 0) {
            try publish(disk, buf, prepare, old.final());
            it = dirty.iterator(.{});
            while (it.next()) |i| try disk.write(fat_start + fat.len + i, &fat[i]);
        }
        try disk.flush();
        try publish(disk, buf, committed, new.final());
        var at: u64 = undefined;
        validate(disk, fat.len, buf, &at, &self.scratch) catch return error.IoError;
        try apply(disk, fat.len, buf, &self.scratch);
        dirty.* = .empty;
        @memset(buf, 0);
    }
};

/// The mount reports a completed recovery only after the final barrier.
pub const Recovery = enum { clean, rollback, replay };

/// Validated recovery decision. Host inspection can read the logical
/// post-recovery sectors without writing the FAT mirrors or clearing the log.
pub const Plan = struct {
    state: Recovery = .clean,
    header: Sector = @splat(0),

    /// Map a home sector to its authoritative on-disk source.
    pub fn source(self: *const Plan, lba: u64) u64 {
        if (self.state == .clean) return lba;
        const len = get(&self.header, 12);
        const redo = self.state == .replay;
        const dst = if (redo) fat_start else fat_start + len;
        if (lba >= dst and lba < dst + len and selected(&self.header, @intCast(lba - dst))) {
            return if (redo) lba + len else lba - len;
        }
        if (redo) for (0..self.header[9]) |i| {
            if (get(&self.header, destinations + i * 4) == lba) return header_lba + 1 + i;
        };
        return lba;
    }
};

/// Validate the commit decision and every required source before writing.
/// The diagnostic sector identifies the header or the failing redo image.
pub fn inspect(disk: Device, fat_len: usize, at: *u64) !Plan {
    at.* = header_lba;
    var plan: Plan = .{};
    const buf = &plan.header;
    try disk.read(header_lba, buf);
    if (mem.allEqual(u8, buf, 0)) return plan;
    if (!mem.eql(u8, buf[0..8], magic) or get(buf, checksum) != Crc.hash(buf[0..checksum]) or
        (buf[8] != prepare and buf[8] != committed) or buf[9] > capacity or
        get(buf, 12) != fat_len or get(buf, 16) != disk.sectors) return error.InvalidHeader;
    plan.state = if (buf[8] == committed) .replay else .rollback;
    var scratch: Sector = undefined;
    try validate(disk, fat_len, buf, at, &scratch);
    return plan;
}

/// Only mount applies a pending transaction to the original device.
pub fn recover(disk: Device, fat_len: usize) !Recovery {
    var at: u64 = undefined;
    const plan = inspect(disk, fat_len, &at) catch return error.IoError;
    var scratch: Sector = undefined;
    if (plan.state != .clean) try apply(disk, fat_len, &plan.header, &scratch);
    return plan.state;
}

fn validate(disk: Device, fat_len: usize, buf: *const Sector, at: *u64, sector: *Sector) !void {
    const redo = buf[8] == committed;
    const src = if (redo) fat_start + fat_len else fat_start;
    var crc = Crc.init();
    for (0..1024) |i| {
        if (!selected(buf, i)) continue;
        if (i >= fat_len) return error.InvalidBitmap;
        try disk.read(src + i, sector);
        crc.update(sector);
    }
    if (crc.final() != get(buf, 20)) return error.InvalidFatDigest;
    if (redo) for (0..buf[9]) |i| {
        const lba = get(buf, destinations + i * 4);
        at.* = header_lba;
        if (lba < fat_start + 2 * fat_len or lba >= disk.sectors) return error.InvalidDestination;
        for (0..i) |previous| {
            if (get(buf, destinations + previous * 4) == lba) return error.DuplicateDestination;
        }
        at.* = header_lba + 1 + i;
        try disk.read(at.*, sector);
        if (Crc.hash(sector) != get(buf, destinations + capacity * 4 + i * 4)) return error.InvalidRedoDigest;
    };
}

fn apply(disk: Device, fat_len: usize, buf: *const Sector, sector: *Sector) !void {
    const redo = buf[8] == committed;
    const src = if (redo) fat_start + fat_len else fat_start;
    const dst = if (redo) fat_start else fat_start + fat_len;
    // Replay never alters its sources. Losing power during replay leaves
    // the same decision and source images available on the next mount.
    for (0..fat_len) |i| {
        if (!selected(buf, i)) continue;
        try disk.read(src + i, sector);
        try disk.write(dst + i, sector);
    }
    if (redo) for (0..buf[9]) |i| {
        try disk.read(header_lba + 1 + i, sector);
        try disk.write(get(buf, destinations + i * 4), sector);
    };
    try disk.flush();
    try disk.write(header_lba, &@as(Sector, @splat(0)));
    try disk.flush();
}
