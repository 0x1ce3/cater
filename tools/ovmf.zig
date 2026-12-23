//! Host tools for QEMU's split 4 MiB OVMF image. Create an empty variable
//! volume in caller-owned scratch space only if the template is missing.
//! The layout follows OvmfPkg/Include/Fdf/VarStore.fdf.inc in EDK2.

const std = @import("std");
const mem = std.mem;

/// Size of the writable pflash bank paired with 0x37c000 bytes of code.
pub const size = 0x84000;

fn checksum(header: []const u8) u16 {
    var sum: u16 = 0;
    var pos: usize = 0;
    while (pos < header.len) : (pos += 2)
        sum -%= mem.readInt(u16, header[pos..][0..2], .little);
    return sum;
}

/// Format one empty authenticated variable store and its recovery journal.
pub fn initialize(bytes: *[size]u8) void {
    @memset(bytes, 0xff);
    const volume = bytes[0..72];
    @memset(volume, 0);
    @memcpy(volume[16..32], "\x8d\x2b\xf1\xff\x96\x76\x8b\x4c\xa9\x85\x27\x47\x07\x5b\x4f\x50");
    mem.writeInt(u64, volume[32..40], size, .little);
    @memcpy(volume[40..44], "_FVH");
    mem.writeInt(u32, volume[44..48], 0x4feff, .little);
    mem.writeInt(u16, volume[48..50], volume.len, .little);
    volume[55] = 2;
    mem.writeInt(u32, volume[56..60], size / 4096, .little);
    mem.writeInt(u32, volume[60..64], 4096, .little);
    mem.writeInt(u16, volume[50..52], checksum(volume), .little);

    const vars = bytes[volume.len..][0..28];
    @memcpy(vars[0..16], "\x78\x2c\xf3\xaa\x7b\x94\x9a\x43\xa1\x80\x2e\x14\x4e\xc3\x77\x92");
    mem.writeInt(u32, vars[16..20], 0x40000 - volume.len, .little);
    vars[20] = 0x5a;
    vars[21] = 0xfe;
    @memset(vars[22..], 0);

    // FTW checks the header with CRC and state still in the erased state.
    const ftw = bytes[0x41000..][0..32];
    @memcpy(ftw[0..16], "\x2b\x29\x58\x9e\x68\x7c\x7d\x49\xa0\xce\x65\x00\xfd\x9f\x1b\x95");
    mem.writeInt(u64, ftw[24..32], 4096 - ftw.len, .little);
    mem.writeInt(u32, ftw[16..20], std.hash.Crc32.hash(ftw), .little);
    ftw[20] = 0xfe;
}

test "OVMF variable bank contains a valid volume, empty store and FTW block" {
    const bytes = try std.testing.allocator.create([size]u8);
    defer std.testing.allocator.destroy(bytes);
    initialize(bytes);
    try std.testing.expectEqual(0, checksum(bytes[0..72]));
    try std.testing.expectEqual(size, mem.readInt(u64, bytes[32..40], .little));
    try std.testing.expectEqual(0x3ffb8, mem.readInt(u32, bytes[88..92], .little));
    try std.testing.expect(mem.allEqual(u8, bytes[100..0x41000], 0xff));
    try std.testing.expectEqual(0x642caf2c, mem.readInt(u32, bytes[0x41010..][0..4], .little));
    try std.testing.expect(mem.allEqual(u8, bytes[0x41020..], 0xff));
}
