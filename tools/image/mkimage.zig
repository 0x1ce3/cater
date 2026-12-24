//! Host-only GPT and FatFs UEFI image builder. One build owns each partition.
//!
//! Produces a standards-compliant 64 MiB GPT raw disk image containing a
//! single FAT32 EFI System Partition populated with:
//!   - `/EFI/BOOT/BOOTRISCV64.EFI` (or specified arch EFI filename)
//!   - `/limine.conf`
//!   - `/boot/cater.elf` and optional `/boot/initrd.tar`
//!
const images = @import("disk_tools").images;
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
// FatFs reserves entries for all sectors before deducting overhead.
const fat_size_sectors: u32 = (part_sectors + 2 + 127) / 128;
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
    try images.formatEfi(part, inputs.efi_name, inputs.efi_bytes, inputs.limine_conf_bytes, inputs.kernel_elf_bytes, inputs.initrd_bytes);
    return image;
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

    const part = img[part_start_lba * sector_size .. (part_end_lba + 1) * sector_size];
    var bytes: [128]u8 = undefined;
    for ([_][]const u8{ "EFI/BOOT/BOOTRI~1.EFI", "EFI/BOOT/BOOTRISCV64.EFI", "limine.conf", "boot/cater.elf", "boot/initrd.tar" }, [_][]const u8{ efi_stub, efi_stub, conf_stub, elf_stub, "USTAR-INITRD-STUB" }) |path, expected| {
        const n = try images.readEfi(alloc, part, path, &bytes);
        try testing.expectEqualStrings(expected, bytes[0..n]);
    }
}
