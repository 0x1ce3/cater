//! Pure-Zig GPT + FAT32 UEFI boot disk image generator.
//!
//! Produces a standards-compliant 64 MiB GPT raw disk image containing a
//! single FAT32 EFI System Partition populated with:
//!   - `/EFI/BOOT/BOOTRISCV64.EFI` (or specified arch EFI filename)
//!   - `/limine.conf`
//!   - `/boot/cater.elf` and optional `/boot/initrd.tar`
//!
//! Building the image directly in Zig removes any host dependency on external
//! utilities (`mtools`, `xorriso`, `parted`) and avoids Windows path-colon
//! parsing issues in QEMU's `vvfat` block driver.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Crc32 = std.hash.Crc32;

const sector_size: usize = 512;
const total_sectors: usize = 131_072; // 64 MiB
const image_size_bytes: usize = total_sectors * sector_size;

const part_start_lba: u64 = 2048;
const part_end_lba: u64 = total_sectors - 35; // Reserve 34 sectors for backup GPT
const part_sectors: u32 = @intCast(part_end_lba - part_start_lba + 1); // 128,990 sectors

const fat_reserved_sectors: u16 = 32;
const fat_num_fats: u8 = 2;
const fat_sectors_per_cluster: u8 = 1; // 512B clusters -> ~126,972 clusters (>= 65,525 FAT32 threshold)
const fat_size_sectors: u32 = 993; // 993 * 128 = 127,104 entries > data clusters + 2
const fat_data_start_sector: u32 = fat_reserved_sectors + fat_num_fats * fat_size_sectors;
const fat_total_clusters: u32 = (part_sectors - fat_data_start_sector) / fat_sectors_per_cluster;

/// EFI System Partition Type GUID: C12A7328-F81F-11D2-BA4B-00A0C93EC93B (mixed-endian GPT wire format).
const esp_type_guid: [16]u8 = .{
    0x28, 0x73, 0x2A, 0xC1,
    0x1F, 0xF8, 0xD2, 0x11,
    0xBA, 0x4B, 0x00, 0xA0,
    0xC9, 0x3E, 0xC9, 0x3B,
};

/// Deterministic disk GUID for reproducible builds.
const disk_guid: [16]u8 = .{
    0xCA, 0x7E, 0x00, 0x01,
    0x52, 0x56, 0x40, 0x00,
    0x80, 0x00, 0x43, 0x41,
    0x54, 0x45, 0x52, 0x01,
};

/// Deterministic ESP partition GUID for reproducible builds.
const esp_part_guid: [16]u8 = .{
    0xCA, 0x7E, 0x00, 0x02,
    0x52, 0x56, 0x40, 0x00,
    0x80, 0x00, 0x43, 0x41,
    0x54, 0x45, 0x52, 0x02,
};

const attr_directory: u8 = 0x10;
const attr_archive: u8 = 0x20;
const attr_lfn: u8 = 0x0F;

/// Input payloads packed into the bootable UEFI disk image.
pub const ImageInputs = struct {
    efi_name: []const u8,
    efi_bytes: []const u8,
    limine_conf_bytes: []const u8,
    kernel_elf_bytes: []const u8,
    initrd_bytes: ?[]const u8 = null,
};

// The four directories each occupy one cluster. Charge each file
// separately so trailing slack is not offered to the next payload.
const cluster_bytes = @as(usize, fat_sectors_per_cluster) * sector_size;
const PayloadSpace = struct {
    available: usize = (fat_total_clusters - 4) * cluster_bytes,

    fn charge(self: *PayloadSpace, len: usize) !void {
        if (len > self.available) return error.OutOfDiskSpace;
        self.available -= mem.alignForward(usize, len, cluster_bytes);
    }

    fn read(self: *PayloadSpace, io: Io, arena: mem.Allocator, path: []const u8) ![]const u8 {
        // The read limit is exclusive. Allow an exact fit.
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(self.available + 1)) catch |err| switch (err) {
            error.StreamTooLong => return self.reportFull(path),
            else => return err,
        };
        self.charge(bytes.len) catch return self.reportFull(path);
        return bytes;
    }

    fn reportFull(self: PayloadSpace, path: []const u8) error{OutOfDiskSpace} {
        std.debug.print("mkimage: {s} exceeds the {d} bytes left on the boot partition\n", .{ path, self.available });
        return error.OutOfDiskSpace;
    }
};

/// Host CLI entry point.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var efi_path: ?[]const u8 = null;
    var efi_name: []const u8 = "BOOTRISCV64.EFI";
    var conf_path: ?[]const u8 = null;
    var kernel_path: ?[]const u8 = null;
    var initrd_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;

    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (mem.eql(u8, arg, "--efi") and idx + 1 < args.len) {
            idx += 1;
            efi_path = args[idx];
        } else if (mem.eql(u8, arg, "--efi-name") and idx + 1 < args.len) {
            idx += 1;
            efi_name = args[idx];
        } else if (mem.eql(u8, arg, "--conf") and idx + 1 < args.len) {
            idx += 1;
            conf_path = args[idx];
        } else if (mem.eql(u8, arg, "--kernel") and idx + 1 < args.len) {
            idx += 1;
            kernel_path = args[idx];
        } else if (mem.eql(u8, arg, "--initrd") and idx + 1 < args.len) {
            idx += 1;
            initrd_path = args[idx];
        } else if (mem.eql(u8, arg, "--out") and idx + 1 < args.len) {
            idx += 1;
            out_path = args[idx];
        } else {
            std.debug.print("mkimage: unknown or incomplete argument: {s}\n", .{arg});
            return error.InvalidArguments;
        }
    }

    if (efi_path == null or conf_path == null or kernel_path == null or out_path == null) {
        std.debug.print(
            "usage: mkimage --efi <BOOT.EFI> [--efi-name BOOTRISCV64.EFI] --conf <limine.conf> --kernel <cater.elf> [--initrd <initrd.tar>] --out <disk.img>\n",
            .{},
        );
        return error.MissingArguments;
    }

    const cwd = Io.Dir.cwd();
    var space = PayloadSpace{};
    const efi_bytes = try space.read(io, arena, efi_path.?);
    const conf_bytes = try space.read(io, arena, conf_path.?);
    const kernel_bytes = try space.read(io, arena, kernel_path.?);
    const initrd_bytes = if (initrd_path) |p| try space.read(io, arena, p) else null;

    const image = try buildImage(arena, .{
        .efi_name = efi_name,
        .efi_bytes = efi_bytes,
        .limine_conf_bytes = conf_bytes,
        .kernel_elf_bytes = kernel_bytes,
        .initrd_bytes = initrd_bytes,
    });

    const out_file = try cwd.createFile(io, out_path.?, .{});
    defer out_file.close(io);

    var write_buf: [16 * 1024]u8 = undefined;
    var fw = out_file.writer(io, &write_buf);
    try fw.interface.writeAll(image);
    try fw.flush();
}

/// Builds a complete 64 MiB GPT + FAT32 disk image in memory.
pub fn buildImage(allocator: mem.Allocator, inputs: ImageInputs) ![]u8 {
    comptime {
        std.debug.assert(fat_total_clusters >= 65_525);
        std.debug.assert(fat_size_sectors * (sector_size / 4) >= fat_total_clusters + 2);
    }

    const image = try allocator.alloc(u8, image_size_bytes);
    errdefer allocator.free(image);
    @memset(image, 0);

    writeProtectiveMbr(image);
    writeGpt(image);

    const part = image[part_start_lba * sector_size .. (part_end_lba + 1) * sector_size];
    var fat = Fat32Builder.init(part);

    // Reserve cluster 2 for the root directory.
    const root_cluster = try fat.allocCluster();
    std.debug.assert(root_cluster == 2);

    // Create directory hierarchy: /EFI, /EFI/BOOT, /boot.
    const efi_dir = try fat.createDirectory(root_cluster, "EFI", "EFI        ");
    const efi_boot_dir = try fat.createDirectory(efi_dir, "BOOT", "BOOT       ");
    const kernel_boot_dir = try fat.createDirectory(root_cluster, "boot", "BOOT       ");

    // Write bootloader binary, Limine config, and kernel ELF.
    const efi_short = makeShortAlias(inputs.efi_name);
    try fat.writeFile(efi_boot_dir, inputs.efi_name, &efi_short, inputs.efi_bytes);
    try fat.writeFile(root_cluster, "limine.conf", "LIMINE~1CON", inputs.limine_conf_bytes);
    try fat.writeFile(kernel_boot_dir, "cater.elf", "CATER   ELF", inputs.kernel_elf_bytes);
    if (inputs.initrd_bytes) |initrd| {
        try fat.writeFile(kernel_boot_dir, "initrd.tar", "INITRD  TAR", initrd);
    }

    fat.finalizeHeaders(false);
    return image;
}

/// Creates an unpartitioned FAT32 data disk without replacing any existing file.
/// The root spans eight clusters. Free space hints stay unknown across writes.
pub fn createDataDisk(io: Io, allocator: mem.Allocator, path: []const u8) !void {
    var image = try Io.Dir.cwd().createFileAtomic(io, path, .{ .make_path = true, .replace = false });
    defer image.deinit(io);

    const root_clusters = 8;
    const prefix = try allocator.alloc(u8, (fat_data_start_sector + root_clusters) * sector_size);
    defer allocator.free(prefix);
    @memset(prefix, 0);
    var fat = Fat32Builder.init(prefix);
    for (0..root_clusters) |i| {
        const cluster = try fat.allocCluster();
        if (i > 0) fat.setFatEntry(cluster - 1, cluster);
    }
    fat.finalizeHeaders(true);
    try image.file.setLength(io, part_sectors * sector_size);
    try image.file.writePositionalAll(io, prefix, 0);
    try image.file.sync(io);
    try image.link(io);
}

/// Writes a protective MBR (LBA 0) spanning the entire GPT disk.
fn writeProtectiveMbr(image: []u8) void {
    const mbr = image[0..sector_size];
    const part0 = mbr[446..462];
    part0[0] = 0x00; // Non-bootable
    part0[1] = 0x00; // Starting CHS
    part0[2] = 0x02;
    part0[3] = 0x00;
    part0[4] = 0xEE; // GPT protective partition type
    part0[5] = 0xFF; // Ending CHS
    part0[6] = 0xFF;
    part0[7] = 0xFF;
    mem.writeInt(u32, part0[8..12], 1, .little);
    mem.writeInt(u32, part0[12..16], @intCast(total_sectors - 1), .little);
    mbr[510] = 0x55;
    mbr[511] = 0xAA;
}

/// Writes both primary (LBA 1..33) and backup (end of disk) GPT headers and entries.
fn writeGpt(image: []u8) void {
    const entry_array_bytes: usize = 128 * 128;
    const primary_entries = image[2 * sector_size .. 2 * sector_size + entry_array_bytes];

    // Populate entry 0 as the EFI System Partition.
    const e0 = primary_entries[0..128];
    @memcpy(e0[0..16], &esp_type_guid);
    @memcpy(e0[16..32], &esp_part_guid);
    mem.writeInt(u64, e0[32..40], part_start_lba, .little);
    mem.writeInt(u64, e0[40..48], part_end_lba, .little);
    mem.writeInt(u64, e0[48..56], 0, .little);
    const label = "EFI SYSTEM";
    for (label, 0..) |ch, i| {
        mem.writeInt(u16, e0[56 + i * 2 ..][0..2], ch, .little);
    }

    const entries_crc = Crc32.hash(primary_entries);

    // Mirror entries to the backup GPT area.
    const backup_entries_lba: u64 = total_sectors - 33;
    const backup_entries = image[backup_entries_lba * sector_size .. backup_entries_lba * sector_size + entry_array_bytes];
    @memcpy(backup_entries, primary_entries);

    writeGptHeader(
        image[1 * sector_size .. 2 * sector_size],
        1,
        total_sectors - 1,
        2,
        entries_crc,
    );
    writeGptHeader(
        image[(total_sectors - 1) * sector_size .. total_sectors * sector_size],
        total_sectors - 1,
        1,
        backup_entries_lba,
        entries_crc,
    );
}

fn writeGptHeader(
    sector: []u8,
    current_lba: u64,
    backup_lba: u64,
    entries_lba: u64,
    entries_crc: u32,
) void {
    @memcpy(sector[0..8], "EFI PART");
    mem.writeInt(u32, sector[8..12], 0x0001_0000, .little); // Revision 1.0
    mem.writeInt(u32, sector[12..16], 92, .little); // Header size
    mem.writeInt(u32, sector[16..20], 0, .little); // CRC placeholder
    mem.writeInt(u32, sector[20..24], 0, .little);
    mem.writeInt(u64, sector[24..32], current_lba, .little);
    mem.writeInt(u64, sector[32..40], backup_lba, .little);
    mem.writeInt(u64, sector[40..48], 34, .little); // First usable LBA
    mem.writeInt(u64, sector[48..56], total_sectors - 34, .little); // Last usable LBA
    @memcpy(sector[56..72], &disk_guid);
    mem.writeInt(u64, sector[72..80], entries_lba, .little);
    mem.writeInt(u32, sector[80..84], 128, .little); // Partition entry count
    mem.writeInt(u32, sector[84..88], 128, .little); // Partition entry size
    mem.writeInt(u32, sector[88..92], entries_crc, .little);

    const header_crc = Crc32.hash(sector[0..92]);
    mem.writeInt(u32, sector[16..20], header_crc, .little);
}

/// Computes the VFAT 8.3 short-name checksum required in every LFN entry.
pub fn lfnChecksum(short_name: *const [11]u8) u8 {
    var sum: u8 = 0;
    for (short_name) |b| {
        sum = ((sum & 1) << 7) +% (sum >> 1) +% b;
    }
    return sum;
}

/// Constructs a valid uppercase 8.3 alias (e.g. `BOOTRISCV64.EFI` -> `BOOTRI~1EFI`).
fn makeShortAlias(name: []const u8) [11]u8 {
    var out: [11]u8 = @splat(' ');
    const dot_idx = mem.lastIndexOfScalar(u8, name, '.');
    const stem = if (dot_idx) |d| name[0..d] else name;
    const ext = if (dot_idx) |d| name[d + 1 ..] else "";

    if (stem.len <= 8 and ext.len <= 3) {
        for (stem, 0..) |c, i| out[i] = std.ascii.toUpper(c);
        for (ext, 0..) |c, i| out[8 + i] = std.ascii.toUpper(c);
    } else {
        const prefix_len = @min(stem.len, 6);
        for (stem[0..prefix_len], 0..) |c, i| out[i] = std.ascii.toUpper(c);
        out[prefix_len] = '~';
        out[prefix_len + 1] = '1';
        const ext_len = @min(ext.len, 3);
        for (ext[0..ext_len], 0..) |c, i| out[8 + i] = std.ascii.toUpper(c);
    }
    return out;
}

const Fat32Builder = struct {
    part: []u8,
    next_cluster: u32 = 2,

    fn init(part: []u8) Fat32Builder {
        var self = Fat32Builder{ .part = part };
        // Initialize reserved FAT entries 0 (media) and 1 (EOC marker).
        self.setFatEntry(0, 0x0FFF_FFF8);
        self.setFatEntry(1, 0x0FFF_FFFF);
        return self;
    }

    fn setFatEntry(self: *Fat32Builder, cluster: u32, value: u32) void {
        const fat1_off: usize = @as(usize, fat_reserved_sectors) * sector_size + @as(usize, cluster) * 4;
        const fat2_off: usize = (@as(usize, fat_reserved_sectors) + fat_size_sectors) * sector_size + @as(usize, cluster) * 4;
        mem.writeInt(u32, self.part[fat1_off..][0..4], value & 0x0FFF_FFFF, .little);
        mem.writeInt(u32, self.part[fat2_off..][0..4], value & 0x0FFF_FFFF, .little);
    }

    fn clusterSlice(self: *Fat32Builder, cluster: u32) []u8 {
        const lba = fat_data_start_sector + (cluster - 2) * fat_sectors_per_cluster;
        const off = @as(usize, lba) * sector_size;
        return self.part[off .. off + @as(usize, fat_sectors_per_cluster) * sector_size];
    }

    fn allocCluster(self: *Fat32Builder) !u32 {
        if (self.next_cluster >= fat_total_clusters + 2) return error.OutOfDiskSpace;
        const clus = self.next_cluster;
        self.next_cluster += 1;
        self.setFatEntry(clus, 0x0FFF_FFFF); // End-of-chain
        return clus;
    }

    fn createDirectory(
        self: *Fat32Builder,
        parent_cluster: u32,
        long_name: []const u8,
        short_name: *const [11]u8,
    ) !u32 {
        const dir_cluster = try self.allocCluster();
        const dir_buf = self.clusterSlice(dir_cluster);

        // Mandatory "." entry pointing to self.
        writeShortDirEntry(dir_buf[0..32], ".          ", attr_directory, dir_cluster, 0);
        // Mandatory ".." entry: FAT32 requires cluster 0 when parent is the root directory.
        const dotdot_cluster: u32 = if (parent_cluster == 2) 0 else parent_cluster;
        writeShortDirEntry(dir_buf[32..64], "..         ", attr_directory, dotdot_cluster, 0);

        try self.appendDirEntry(parent_cluster, long_name, short_name, attr_directory, dir_cluster, 0);
        return dir_cluster;
    }

    fn writeFile(
        self: *Fat32Builder,
        parent_cluster: u32,
        long_name: []const u8,
        short_name: *const [11]u8,
        data: []const u8,
    ) !void {
        var first_cluster: u32 = 0;
        var prev_cluster: u32 = 0;

        var offset: usize = 0;
        while (offset < data.len) {
            const clus = try self.allocCluster();
            if (first_cluster == 0) {
                first_cluster = clus;
            } else {
                self.setFatEntry(prev_cluster, clus);
            }
            prev_cluster = clus;

            const chunk_len = @min(cluster_bytes, data.len - offset);
            const dest = self.clusterSlice(clus);
            @memcpy(dest[0..chunk_len], data[offset .. offset + chunk_len]);
            offset += chunk_len;
        }

        try self.appendDirEntry(
            parent_cluster,
            long_name,
            short_name,
            attr_archive,
            first_cluster,
            @intCast(data.len),
        );
    }

    fn appendDirEntry(
        self: *Fat32Builder,
        dir_cluster: u32,
        long_name: []const u8,
        short_name: *const [11]u8,
        attr: u8,
        first_cluster: u32,
        file_size: u32,
    ) !void {
        const lfn_count: usize = (long_name.len + 12) / 13;
        const slots_needed = lfn_count + 1;

        const dir_buf = self.clusterSlice(dir_cluster);
        const max_slots = dir_buf.len / 32;
        var slot: usize = 0;
        while (slot < max_slots) : (slot += 1) {
            if (dir_buf[slot * 32] == 0x00) break;
        }
        if (slot + slots_needed > max_slots) return error.DirectoryFull;

        const csum = lfnChecksum(short_name);
        // Write VFAT LFN entries in reverse sequence order, highest sequence first with bit 0x40 set.
        var seq: usize = lfn_count;
        while (seq > 0) : (seq -= 1) {
            const entry = dir_buf[slot * 32 ..][0..32];
            @memset(entry, 0);
            entry[0] = @intCast(seq | (if (seq == lfn_count) @as(usize, 0x40) else 0));
            entry[11] = attr_lfn;
            entry[12] = 0;
            entry[13] = csum;
            entry[26] = 0;
            entry[27] = 0;

            const base_char = (seq - 1) * 13;
            const char_offsets = [13]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };
            for (char_offsets, 0..) |byte_off, i| {
                const str_idx = base_char + i;
                const code_unit: u16 = if (str_idx < long_name.len)
                    long_name[str_idx]
                else if (str_idx == long_name.len)
                    0x0000
                else
                    0xFFFF;
                mem.writeInt(u16, entry[byte_off..][0..2], code_unit, .little);
            }
            slot += 1;
        }

        writeShortDirEntry(dir_buf[slot * 32 ..][0..32], short_name, attr, first_cluster, file_size);
    }

    fn finalizeHeaders(self: *Fat32Builder, data_volume: bool) void {
        // Boot sector (BPB) at sector 0 and backup at sector 6.
        const bpb = self.part[0..sector_size];
        bpb[0] = 0xEB;
        bpb[1] = 0x58;
        bpb[2] = 0x90;
        @memcpy(bpb[3..11], "MSDOS5.0");
        mem.writeInt(u16, bpb[11..13], sector_size, .little);
        bpb[13] = fat_sectors_per_cluster;
        mem.writeInt(u16, bpb[14..16], fat_reserved_sectors, .little);
        bpb[16] = fat_num_fats;
        mem.writeInt(u16, bpb[17..19], 0, .little);
        mem.writeInt(u16, bpb[19..21], 0, .little);
        bpb[21] = 0xF8;
        mem.writeInt(u16, bpb[22..24], 0, .little);
        mem.writeInt(u16, bpb[24..26], 63, .little);
        mem.writeInt(u16, bpb[26..28], 255, .little);
        mem.writeInt(u32, bpb[28..32], if (data_volume) 0 else part_start_lba, .little);
        mem.writeInt(u32, bpb[32..36], part_sectors, .little);
        mem.writeInt(u32, bpb[36..40], fat_size_sectors, .little);
        mem.writeInt(u16, bpb[40..42], 0, .little);
        mem.writeInt(u16, bpb[42..44], 0, .little);
        mem.writeInt(u32, bpb[44..48], 2, .little); // Root cluster
        mem.writeInt(u16, bpb[48..50], 1, .little); // FSInfo sector
        mem.writeInt(u16, bpb[50..52], 6, .little); // Backup boot sector
        bpb[64] = 0x80;
        bpb[66] = 0x29;
        mem.writeInt(u32, bpb[67..71], if (data_volume) 0xCA7E_5002 else 0xCA7E_5001, .little);
        @memcpy(bpb[71..82], if (data_volume) "CATER DATA " else "CATER EFI  ");
        @memcpy(bpb[82..90], "FAT32   ");
        bpb[510] = 0x55;
        bpb[511] = 0xAA;

        // FSInfo sector at sector 1 and backup at sector 7.
        const fsi = self.part[sector_size .. 2 * sector_size];
        mem.writeInt(u32, fsi[0..4], 0x4161_5252, .little);
        mem.writeInt(u32, fsi[484..488], 0x6141_7272, .little);
        const used_clusters = self.next_cluster - 2;
        mem.writeInt(u32, fsi[488..492], if (data_volume) 0xffff_ffff else fat_total_clusters - used_clusters, .little);
        mem.writeInt(u32, fsi[492..496], if (data_volume) 0xffff_ffff else self.next_cluster, .little);
        mem.writeInt(u32, fsi[508..512], 0xAA55_0000, .little);

        @memcpy(self.part[6 * sector_size .. 7 * sector_size], bpb);
        @memcpy(self.part[7 * sector_size .. 8 * sector_size], fsi);
    }
};

fn writeShortDirEntry(
    entry: []u8,
    short_name: *const [11]u8,
    attr: u8,
    first_cluster: u32,
    file_size: u32,
) void {
    @memset(entry, 0);
    @memcpy(entry[0..11], short_name);
    entry[11] = attr;
    mem.writeInt(u16, entry[20..22], @intCast(first_cluster >> 16), .little);
    mem.writeInt(u16, entry[26..28], @intCast(first_cluster & 0xFFFF), .little);
    mem.writeInt(u32, entry[28..32], file_size, .little);
}

test "boot payloads count directory clusters, file slack and an exact fit" {
    var space = PayloadSpace{};
    try space.charge(1);
    try space.charge(0);
    try space.charge(cluster_bytes + 1);
    const rest = (fat_total_clusters - 7) * cluster_bytes;
    try std.testing.expect(rest > 48 * 1024 * 1024);
    try std.testing.expectError(error.OutOfDiskSpace, space.charge(rest + 1));
    try space.charge(rest);
    try std.testing.expectEqual(0, space.available);
    try space.charge(0);
    try std.testing.expectError(error.OutOfDiskSpace, space.charge(1));
}

test "mkimage generates valid GPT CRC32, FAT32 cluster threshold, and VFAT LFN entries" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const efi_stub = "MZ-FAKE-RISCV64-EFI-PAYLOAD";
    const conf_stub = "timeout: 0\n/Cater\nprotocol: limine\n";
    const elf_stub = "\x7fELF-FAKE-KERNEL-IMAGE";

    const img = try buildImage(alloc, .{
        .efi_name = "BOOTRISCV64.EFI",
        .efi_bytes = efi_stub,
        .limine_conf_bytes = conf_stub,
        .kernel_elf_bytes = elf_stub,
        .initrd_bytes = "USTAR-INITRD-STUB",
    });
    defer alloc.free(img);

    try testing.expectEqual(image_size_bytes, img.len);

    // Verify Protective MBR signature and GPT partition marker.
    try testing.expectEqual(@as(u8, 0xEE), img[446 + 4]);
    try testing.expectEqual(@as(u8, 0x55), img[510]);
    try testing.expectEqual(@as(u8, 0xAA), img[511]);

    // Verify Primary GPT header signature and CRC32.
    const hdr = img[sector_size .. 2 * sector_size];
    try testing.expectEqualStrings("EFI PART", hdr[0..8]);
    const stored_crc = mem.readInt(u32, hdr[16..20], .little);
    var hdr_copy: [92]u8 = undefined;
    @memcpy(&hdr_copy, hdr[0..92]);
    mem.writeInt(u32, hdr_copy[16..20], 0, .little);
    try testing.expectEqual(stored_crc, Crc32.hash(&hdr_copy));

    // Verify FAT32 boot signature and filesystem label.
    const bpb = img[part_start_lba * sector_size ..][0..sector_size];
    try testing.expectEqualStrings("FAT32   ", bpb[82..90]);
    try testing.expectEqual(@as(u8, 0x55), bpb[510]);
    try testing.expectEqual(@as(u8, 0xAA), bpb[511]);

    // Verify short-name aliasing and LFN checksum determinism.
    const short_efi = makeShortAlias("BOOTRISCV64.EFI");
    try testing.expectEqualStrings("BOOTRI~1EFI", &short_efi);
    try testing.expectEqual(lfnChecksum(&short_efi), lfnChecksum("BOOTRI~1EFI"));
}
