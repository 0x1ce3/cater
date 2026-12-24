//! Layer 3 ACPI table discovery. The BSP reads firmware-owned ACPI memory
//! through the kernel direct map after the PMM has excluded those pages.
//! A physical pointer is never followed outside a mapped firmware range.

const std = @import("std");
const boot = @import("../../boot/boot_info.zig");
const PhysAddr = boot.PhysAddr;
const layout = @import("pci_layout.zig");
const mem = std.mem;

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn validSum(bytes: []const u8) bool {
    var sum: u8 = 0;
    for (bytes) |v| sum +%= v;
    return sum == 0;
}

fn mapped(map: []const boot.MemoryRegion, base: PhysAddr, size: u64) bool {
    if (base.isNull() or size == 0 or size > 1 << 20) return false;
    for (map) |region| {
        switch (region.kind) {
            .acpi_reclaimable, .acpi_nvs, .bootloader_reclaimable => {},
            else => continue,
        }
        if (base.value >= region.base.value and size <= region.length and
            base.value - region.base.value <= region.length - size) return true;
    }
    return false;
}

fn bytesAt(map: []const boot.MemoryRegion, base: PhysAddr, size: usize) ![]const u8 {
    if (!mapped(map, base, size)) return error.InvalidAcpiAddress;
    return base.toManyPtr(u8)[0..size];
}

fn table(map: []const boot.MemoryRegion, base: PhysAddr) ![]const u8 {
    const header = try bytesAt(map, base, 36);
    const length = read(u32, header, 4);
    if (length < header.len) return error.InvalidAcpiLength;
    const body = try bytesAt(map, base, length);
    if (!validSum(body)) return error.InvalidAcpiChecksum;
    return body;
}

const Directory = struct {
    map: []const boot.MemoryRegion,
    entries: []const u8,

    fn open(info: *const boot.BootInfo) !Directory {
        const ptr = info.rsdp_phys orelse return error.MissingRsdp;
        const map = info.memory_map;
        const rsdp = try bytesAt(map, ptr, 36);
        if (!mem.eql(u8, rsdp[0..8], "RSD PTR ") or rsdp[15] < 2 or !validSum(rsdp[0..20]) or
            read(u32, rsdp, 20) != rsdp.len or !validSum(rsdp)) return error.InvalidRsdp;
        const xsdt = try table(map, .fromInt(read(u64, rsdp, 24)));
        if (!mem.eql(u8, xsdt[0..4], "XSDT") or (xsdt.len - 36) % 8 != 0) return error.InvalidXsdt;
        return .{ .map = map, .entries = xsdt[36..] };
    }

    fn find(self: Directory, signature: *const [4]u8) ![]const u8 {
        var pos: usize = 0;
        while (pos < self.entries.len) : (pos += 8) {
            const base: PhysAddr = .fromInt(read(u64, self.entries, pos));
            if (mem.eql(u8, try bytesAt(self.map, base, 4), signature)) return table(self.map, base);
        }
        return error.MissingAcpiTable;
    }
};

const Interrupts = struct {
    local: PhysAddr,
    io: PhysAddr,
    ids: u64,
};

fn madt(bytes: []const u8) !Interrupts {
    if (bytes.len < 44) return error.InvalidMadt;
    var local: PhysAddr = .fromInt(read(u32, bytes, 36));
    var io: ?PhysAddr = null;
    var ids: u64 = 0;
    var pos: usize = 44;
    while (pos < bytes.len) {
        if (bytes.len - pos < 2) return error.InvalidMadt;
        const size = bytes[pos + 1];
        if (size < 2 or size > bytes.len - pos) return error.InvalidMadt;
        const row = bytes[pos..][0..size];
        switch (row[0]) {
            0 => {
                if (size != 8) return error.InvalidMadt;
                if (read(u32, row, 4) & 1 != 0) {
                    if (row[3] >= 64) return error.InvalidDestination;
                    const bit = @as(u64, 1) << @intCast(row[3]);
                    if (ids & bit != 0) return error.InvalidDestination;
                    ids |= bit;
                }
            },
            1 => {
                if (size != 12 or io != null or read(u32, row, 8) != 0) return error.UnsupportedIoApic;
                io = .fromInt(read(u32, row, 4));
            },
            5 => {
                if (size != 12) return error.InvalidMadt;
                local = .fromInt(read(u64, row, 4));
            },
            else => {},
        }
        pos += size;
    }
    const chip = io orelse return error.MissingIoApic;
    if (local.isNull() or chip.isNull() or !local.isAligned(4096) or !chip.isAligned(4096) or
        chip.value == local.value or ids == 0) return error.InvalidMadt;
    return .{ .local = local, .io = chip, .ids = ids };
}

const Range = struct {
    base: PhysAddr,
    length: u64,

    fn overlaps(a: Range, b: Range) bool {
        if (a.length == 0 or b.length == 0) return false;
        if (a.base.value >= b.base.value) return a.base.value - b.base.value < b.length;
        return b.base.value - a.base.value < a.length;
    }

    fn validate(self: Range, map: []const boot.MemoryRegion, pci: bool) !void {
        if (self.length == 0 or self.base.value > std.math.maxInt(u64) - self.length)
            return error.InvalidAperture;
        for (map) |region| {
            // A PCI display may already own the boot framebuffer.
            if (region.kind == .reserved or (pci and region.kind == .framebuffer)) continue;
            if (self.overlaps(.{ .base = region.base, .length = region.length })) return error.MemoryConflict;
        }
    }
};

/// Firmware resources used by the PC device drivers. No AML method is run.
pub const Resources = struct {
    local: PhysAddr,
    io: PhysAddr,
    control: u16,
    timer: u16,
    century: u8,
    ecam: PhysAddr,
    buses: layout.BusRange,
    dsdt: []const u8,

    /// Check all claims before writing an APIC register or probing a BAR.
    pub fn validateMmio(self: Resources, map: []const boot.MemoryRegion, windows: []const layout.Window) !void {
        const registers = [_]Range{
            .{ .base = self.local, .length = 4096 },
            .{ .base = self.io, .length = 4096 },
            .{ .base = self.ecam, .length = (@as(u64, self.buses.last) + 1) << 20 },
        };
        for (registers, 0..) |range, i| {
            try range.validate(map, false);
            for (registers[0..i]) |prev| if (range.overlaps(prev)) return error.RegisterConflict;
        }
        for (windows, 0..) |window, i| {
            const range = Range{ .base = window.phys, .length = window.size };
            try range.validate(map, true);
            for (registers) |reg| if (range.overlaps(reg)) return error.RegisterConflict;
            for (windows[0..i]) |prev| {
                if (range.overlaps(.{ .base = prev.phys, .length = prev.size })) return error.WindowConflict;
            }
        }
    }
};

fn port(bytes: []const u8, offset: usize) !u16 {
    const value = read(u32, bytes, offset);
    if (value == 0 or value > 0xfffc) return error.InvalidPmPort;
    return @intCast(value);
}

/// Resolve one segment-zero PCI root and a single xAPIC interrupt domain.
pub fn discover(info: *const boot.BootInfo) !Resources {
    const tables = try Directory.open(info);
    const irq = try madt(try tables.find("APIC"));
    for (info.cpu_descriptors) |cpu| {
        if (cpu.arch_id >= 64 or irq.ids & (@as(u64, 1) << @intCast(cpu.arch_id)) == 0)
            return error.UnknownProcessor;
    }
    const config = try tables.find("MCFG");
    if (config.len != 60 or read(u16, config, 52) != 0 or config[54] != 0) return error.UnsupportedPciSegment;
    const ecam: PhysAddr = .fromInt(read(u64, config, 44));
    if (ecam.isNull() or !ecam.isAligned(1 << 20) or ecam.value > std.math.maxInt(u64) - (256 << 20)) return error.InvalidEcam;
    const fadt = try tables.find("FACP");
    if (fadt.len < 116 or fadt[89] != 2 or fadt[91] != 4 or fadt[108] > 127) return error.InvalidFadt;
    const extended = if (fadt.len >= 148) read(u64, fadt, 140) else 0;
    const dsdt = try table(info.memory_map, .fromInt(if (extended != 0) extended else read(u32, fadt, 40)));
    if (!mem.eql(u8, dsdt[0..4], "DSDT")) return error.InvalidDsdt;
    return .{
        .local = irq.local,
        .io = irq.io,
        .control = try port(fadt, 64),
        .timer = try port(fadt, 76),
        .century = fadt[108],
        .ecam = ecam,
        .buses = .{ .first = config[54], .last = config[55] },
        .dsdt = dsdt[36..],
    };
}

test "ACPI direct map requires a complete firmware-owned table" {
    const regions = [_]boot.MemoryRegion{
        .{ .kind = .acpi_reclaimable, .base = .fromInt(0x4000), .length = 0x1000 },
        .{ .kind = .usable, .base = .fromInt(0x5000), .length = 0x1000 },
    };
    try std.testing.expect(mapped(&regions, .fromInt(0x4f00), 256));
    try std.testing.expect(!mapped(&regions, .fromInt(0x4f00), 257));
    try std.testing.expect(!mapped(&regions, .fromInt(0x5000), 1));
    try std.testing.expect(!mapped(&regions, .fromInt(std.math.maxInt(u64)), 64));
    try std.testing.expect(validSum(&.{ 1, 0xff }));
    try std.testing.expect(!validSum(&.{ 1, 0xfe }));
}

test "MADT walker rejects duplicate destinations, short records and extra domains" {
    const header = @as([36]u8, @splat(0)) ++ [_]u8{ 0, 0, 0x20, 0, 1, 0, 0, 0 };
    const processor = [_]u8{ 0, 8, 0, 2, 1, 0, 0, 0 };
    const chip = [_]u8{ 1, 12, 1, 0, 0, 0, 0x40, 0, 0, 0, 0, 0 };
    const data = header ++ chip ++ processor;
    try std.testing.expectEqual(4, (try madt(&data)).ids);
    try std.testing.expectError(error.InvalidDestination, madt(&(data ++ processor)));
    try std.testing.expectError(error.InvalidMadt, madt(data[0 .. data.len - 1]));
    try std.testing.expectError(error.InvalidMadt, madt(&(data ++ [_]u8{ 1, 0 })));
    try std.testing.expectError(error.UnsupportedIoApic, madt(&(data ++ chip)));
}

test "ACPI apertures cannot alias RAM, tables or another register block" {
    const t = std.testing;
    const map = [_]boot.MemoryRegion{
        .{ .kind = .usable, .base = .fromInt(0), .length = 0x100000 },
        .{ .kind = .acpi_nvs, .base = .fromInt(0x100000), .length = 4096 },
        .{ .kind = .framebuffer, .base = .fromInt(0x500000), .length = 4096 },
    };
    const pc: Resources = .{
        .local = .fromInt(0x200000),
        .io = .fromInt(0x201000),
        .ecam = .fromInt(0x300000),
        .buses = .{ .first = 0, .last = 1 },
        .control = 1,
        .timer = 2,
        .century = 0,
        .dsdt = "",
    };
    var w = [_]layout.Window{.{ .bus = 0, .phys = .fromInt(0x500000), .size = 4096, .prefetch = false }};
    try pc.validateMmio(&map, &w);
    try t.expectError(error.WindowConflict, pc.validateMmio(&map, &.{ w[0], w[0] }));
    w[0].phys = .fromInt(0x4ff001);
    try t.expectError(error.RegisterConflict, pc.validateMmio(&map, &w));
    w[0].phys = .fromInt(0x1ff001);
    try t.expectError(error.RegisterConflict, pc.validateMmio(&map, &w));
    w[0].phys = .fromInt(0x100000);
    try t.expectError(error.MemoryConflict, pc.validateMmio(&map, &w));
    w[0].phys = .fromInt(0xff000);
    try t.expectError(error.MemoryConflict, pc.validateMmio(&map, &w));
    w[0].phys = .fromInt(std.math.maxInt(u64) - 1);
    try t.expectError(error.InvalidAperture, pc.validateMmio(&map, &w));
}
