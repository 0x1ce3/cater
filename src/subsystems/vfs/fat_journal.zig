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
            var sector: Sector = undefined;
            try disk.read(fat_start + i, &sector);
            old.update(&sector);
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
        try replay(disk, fat.len, buf);
        dirty.* = .empty;
        self.* = .{};
    }
};

/// The mount reports a completed recovery only after the final barrier.
pub const Recovery = enum { clean, rollback, replay };

/// Called after geometry validation and before comparing FATs. An unknown
/// or corrupt record never authorizes a write, even to a reserved sector.
pub fn recover(disk: Device, fat_len: usize) !Recovery {
    var buf: Sector = undefined;
    try disk.read(header_lba, &buf);
    if (mem.allEqual(u8, &buf, 0)) return .clean;
    if (!mem.eql(u8, buf[0..8], magic) or get(&buf, checksum) != Crc.hash(buf[0..checksum]) or
        (buf[8] != prepare and buf[8] != committed) or buf[9] > capacity or
        get(&buf, 12) != fat_len or get(&buf, 16) != disk.sectors) return error.IoError;
    try replay(disk, fat_len, &buf);
    return if (buf[8] == committed) .replay else .rollback;
}

fn replay(disk: Device, fat_len: usize, buf: *const Sector) !void {
    const redo = buf[8] == committed;
    const src = if (redo) fat_start + fat_len else fat_start;
    const dst = if (redo) fat_start else fat_start + fat_len;
    var sector: Sector = undefined;
    var crc = Crc.init();
    for (0..1024) |i| {
        if (!selected(buf, i)) continue;
        if (i >= fat_len) return error.IoError;
        try disk.read(src + i, &sector);
        crc.update(&sector);
    }
    if (crc.final() != get(buf, 20)) return error.IoError;
    if (redo) for (0..buf[9]) |i| {
        const lba = get(buf, destinations + i * 4);
        if (lba < fat_start + 2 * fat_len or lba >= disk.sectors) return error.IoError;
        try disk.read(header_lba + 1 + i, &sector);
        if (Crc.hash(&sector) != get(buf, destinations + capacity * 4 + i * 4)) return error.IoError;
    };
    // Replay never alters its sources. Losing power during replay leaves
    // the same decision and source images available on the next mount.
    for (0..fat_len) |i| {
        if (!selected(buf, i)) continue;
        try disk.read(src + i, &sector);
        try disk.write(dst + i, &sector);
    }
    if (redo) for (0..buf[9]) |i| {
        try disk.read(header_lba + 1 + i, &sector);
        try disk.write(get(buf, destinations + i * 4), &sector);
    };
    try disk.flush();
    try disk.write(header_lba, &@as(Sector, @splat(0)));
    try disk.flush();
}
