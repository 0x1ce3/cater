//! Layer 3 PCI resource decoding. All input is borrowed, immutable firmware
//! or configuration data. Reject overflow before forming any MMIO address.

const std = @import("std");
const mem = std.mem;
const addr = @import("../../mm/addr.zig");

/// PCI address of an enumerated function.
pub const Bdf = struct {
    bus: u8,
    slot: u5,
    function: u3,

    /// ECAM byte offset from the first bus covered by this host.
    pub fn offset(self: Bdf, first_bus: u8) u32 {
        return (@as(u32, self.bus - first_bus) << 20) | (@as(u32, self.slot) << 15) |
            (@as(u32, self.function) << 12);
    }

    /// PCI phys.hi as encoded by the Open Firmware interrupt-map binding.
    fn high(self: Bdf) u32 {
        return self.offset(0) >> 4;
    }
};

fn cell(raw: []const u8) u32 {
    return mem.readInt(u32, raw[0..4], .big);
}

fn cells(raw: []const u8) u64 {
    return mem.readInt(u64, raw[0..8], .big);
}

/// Validated bus numbers and one MiB of ECAM per bus.
pub const BusRange = struct {
    first: u8,
    last: u8,

    /// Restricts enumeration to the host's declared, mapped aperture.
    pub fn parse(raw: []const u8, bytes: u64) ?BusRange {
        if (raw.len != 8) return null;
        const first = cell(raw);
        const last = cell(raw[4..]);
        if (first > last or last > 255 or last - first + 1 > bytes >> 20) return null;
        return .{ .first = @intCast(first), .last = @intCast(last) };
    }
};

/// Validated upstream path for every reachable bus. Parent numbers strictly
/// decrease so INTx routing and resource walks need no recursive stack.
pub const Topology = struct {
    buses: BusRange,
    upstream: [256]?Bdf = @splat(null),
    limits: [256]u8 = @splat(0),

    /// Reject overlapping sibling ranges and descendants that leave
    /// their parent bridge's subordinate range.
    pub fn attach(self: *Topology, bridge: Bdf, primary: u8, secondary: u8, last: u8) !void {
        if (secondary == 0 and last == 0) return;
        if (primary != bridge.bus or secondary <= primary or last < secondary or last > self.buses.last)
            return error.InvalidBridge;
        if (primary != self.buses.first and (self.upstream[primary] == null or last > self.limits[primary]))
            return error.InvalidBridge;
        for (self.upstream, 0..) |other, first| {
            const parent = other orelse continue;
            if (parent.bus == primary and first <= last and self.limits[first] >= secondary)
                return error.ConflictingBuses;
        }
        self.upstream[secondary] = bridge;
        self.limits[secondary] = last;
    }
};

/// One host MMIO translation. Child addresses belong to the PCI bus.
/// The parent address is a CPU physical address used only by the mapper.
pub const Window = struct {
    bus: u64,
    phys: addr.PhysAddr,
    size: u64,
    prefetch: bool,

    /// Parse a single row of the 3/2/2-cell FDT ranges property.
    pub fn parse(row: []const u8) error{InvalidWindow}!?Window {
        if (row.len != 28) return error.InvalidWindow;
        const flags = cell(row);
        const space = (flags >> 24) & 3;
        if (space != 2 and space != 3) return null;
        const child = cells(row[4..]);
        const parent = cells(row[12..]);
        const span = cells(row[20..]);
        if (span == 0 or child > std.math.maxInt(u64) - (span - 1) or
            parent > std.math.maxInt(u64) - (span - 1)) return error.InvalidWindow;
        if (space == 2 and child + (span - 1) > std.math.maxInt(u32)) return error.InvalidWindow;
        return .{
            .bus = child,
            .phys = addr.PhysAddr.fromInt(parent),
            .size = span,
            .prefetch = flags & (1 << 30) != 0,
        };
    }

    /// Translate an entire BAR only if it fits in this one window.
    pub fn map(self: Window, base: u64, size: u64) ?addr.PhysAddr {
        if (size == 0 or base < self.bus or size > self.size or base - self.bus > self.size - size) return null;
        return self.phys.add(base - self.bus);
    }
};

/// Translates one contiguous memory BAR through a PCI host's ranges property.
pub fn translate(ranges: []const u8, base: u64, size: u64) ?addr.PhysAddr {
    if (ranges.len % 28 != 0) return null;
    var pos: usize = 0;
    while (pos < ranges.len) : (pos += 28) {
        const window = (Window.parse(ranges[pos..][0..28]) catch return null) orelse continue;
        if (window.map(base, size)) |phys| return phys;
    }
    return null;
}

const Routing = @import("../irq/layout.zig").Routing;

/// Resolve one masked INTx pin in a host whose wired interrupt parents
/// all use the selected domain with no parent unit address cells.
pub fn route(map: []const u8, mask: []const u8, domain: Routing, bdf: Bdf, pin: u8) ?u32 {
    if (domain.cells != 1 and domain.cells != 2) return null;
    const width = 20 + @as(usize, domain.cells) * 4;
    if (map.len % width != 0 or mask.len != 16 or pin < 1 or pin > 4) return null;
    const key = [_]u32{ bdf.high(), 0, 0, pin };
    var pos: usize = 0;
    var result: ?u32 = null;
    while (pos < map.len) : (pos += width) {
        const row = map[pos..][0..width];
        const irq = domain.decode(cell(row[16..]), row[20..]) orelse return null;
        for (key, 0..) |value, i| {
            if ((value ^ cell(row[i * 4 ..])) & cell(mask[i * 4 ..]) != 0) break;
        } else {
            if (result != null) return null;
            result = irq;
        }
    }
    return result;
}

/// A type-0 or type-1 memory BAR after a size probe with decoding off.
pub const Bar = struct {
    base: u64,
    size: u64,

    /// A zero base describes an unassigned BAR. Ignore unimplemented slots.
    pub fn measure(raw: u64, readback: u64) error{InvalidBar}!?Bar {
        const kind = raw & 7;
        if (kind != 0 and kind != 4) return error.InvalidBar;
        const width: u64 = if (kind == 4) std.math.maxInt(u64) else 0xffff_ffff;
        const base = raw & width & ~@as(u64, 15);
        const mask = readback & width & ~@as(u64, 15);
        if (mask == 0) {
            if (base != 0 or kind != 0) return error.InvalidBar;
            return null;
        }
        const size = (width ^ mask) + 1;
        if (!std.math.isPowerOfTwo(size) or base & (size - 1) != 0) return error.InvalidBar;
        return .{ .base = base, .size = size };
    }

    /// Only assigned BARs may be mapped into a device driver.
    pub fn decode(raw: u64, readback: u64) ?Bar {
        const bar = (measure(raw, readback) catch return null) orelse return null;
        if (bar.base == 0) return null;
        return bar;
    }
};

/// Vendor capability window relative to one of the six endpoint BARs.
pub const Region = struct {
    bar: u8,
    offset: u32,
    length: u32,

    /// Checks the complete capability extent, including unused trailing bytes.
    pub fn fits(self: Region, bar: Bar) bool {
        return @as(u64, self.offset) + self.length <= bar.size;
    }
};

/// Modern VirtIO capabilities required for split queues and INTx.
pub const Capabilities = struct {
    common: Region,
    notify: Region,
    isr: Region,
    device: ?Region,
    multiplier: u32,

    /// Follows the conventional PCI list with cycle and extent checks. The
    /// first instance of each supported type wins, regardless of list order.
    pub fn parse(cfg: *const [256]u8, device_bytes: u32) ?Capabilities {
        if (cfg[6] & 0x10 == 0) return null;
        var offset: usize = cfg[0x34];
        var regions: [4]?Region = @splat(null);
        var seen = std.bit_set.Static(64).empty;
        var multiplier: u32 = 0;
        while (offset != 0) {
            if (offset < 0x40 or offset & 3 != 0 or seen.isSet(offset / 4)) return null;
            seen.set(offset / 4);
            const cap = cfg[offset..];
            offset = cap[1];
            if (cap[0] != 9) continue;
            const kind = cap[3];
            if (kind == 0 or kind > 4) continue;
            if (cap[2] < 16 or cap[2] > cap.len) return null;
            // Skip reserved BAR selectors so a later valid instance can win.
            if (cap[4] >= 6 or regions[kind - 1] != null) continue;
            const region = Region{
                .bar = cap[4],
                .offset = mem.readInt(u32, cap[8..12], .little),
                .length = mem.readInt(u32, cap[12..16], .little),
            };
            const minimum = [_]u32{ 56, 2, 1, device_bytes };
            const alignment = [_]u32{ 4, 2, 1, 4 };
            if (region.length < minimum[kind - 1] or
                region.offset % alignment[kind - 1] != 0) return null;
            if (kind == 2) {
                if (cap[2] < 20) return null;
                multiplier = mem.readInt(u32, cap[16..20], .little);
                if (multiplier != 0 and (multiplier < 2 or !std.math.isPowerOfTwo(multiplier))) return null;
            }
            regions[kind - 1] = region;
        }
        return .{
            .common = regions[0] orelse return null,
            .notify = regions[1] orelse return null,
            .isr = regions[2] orelse return null,
            .device = if (device_bytes == 0) null else regions[3] orelse return null,
            .multiplier = multiplier,
        };
    }

    /// Returns the relative byte offset of a 16-bit queue doorbell.
    pub fn doorbell(self: Capabilities, index: u16) ?u64 {
        const offset = @as(u64, index) * self.multiplier;
        return if (offset + 2 <= self.notify.length) offset else null;
    }
};

const testing = std.testing;

fn encode(comptime n: usize, input: [n]u32) [n * 4]u8 {
    var out: [n * 4]u8 = undefined;
    for (input, 0..) |v, i| mem.writeInt(u32, out[i * 4 ..][0..4], v, .big);
    return out;
}

test "PCI validates ECAM extent and routes INTx using the masked root BDF" {
    const range = encode(2, .{ 4, 6 });
    try testing.expect(BusRange.parse(&range, 2 << 20) == null);
    const buses = BusRange.parse(&range, 3 << 20).?;
    const bdf = Bdf{ .bus = 5, .slot = 6, .function = 3 };
    try testing.expectEqual(0x133000, bdf.offset(buses.first));
    const entries = encode(12, .{ 0, 0, 0, 1, 9, 32, 0x1000, 0, 0, 1, 9, 34 });
    const mask = encode(4, .{ 0x1800, 0, 0, 7 });
    const legacy: Routing = .{ .phandle = 9, .sources = 95, .cells = 1 };
    const aia: Routing = .{ .phandle = 12, .sources = 96, .cells = 2 };
    const extended = encode(14, .{ 0, 0, 0, 1, 12, 32, 4, 0x1000, 0, 0, 1, 12, 34, 4 });
    try testing.expectEqual(34, route(&extended, &mask, aia, bdf, 1).?);
    try testing.expect(route(extended[0..55], &mask, aia, bdf, 1) == null);
    try testing.expect(route(&extended, &mask, legacy, bdf, 1) == null);
    const duplicate = extended[28..].* ++ extended[28..].*;
    try testing.expect(route(&duplicate, &mask, aia, bdf, 1) == null);
    try testing.expectEqual(34, route(&entries, &mask, legacy, bdf, 1).?);
    try testing.expect(route(&entries, &mask, legacy, bdf, 2) == null);
    try testing.expect(route(&entries, &mask, .{ .phandle = 8, .sources = 95, .cells = 1 }, bdf, 1) == null);
    try testing.expect(route(entries[0..47], &mask, legacy, bdf, 1) == null);
}

test "PCI translates assigned 32-bit and 64-bit BARs without crossing windows" {
    const ranges = encode(14, .{ 0x01000000, 0, 0, 0, 0, 0, 65536, 0x03000000, 1, 0, 4, 0, 0, 0x8000 });
    try testing.expect(translate(&ranges, 0x1000, 8) == null);
    try testing.expectEqual(0x400004000, translate(&ranges, 0x100004000, 0x4000).?.value);
    try testing.expect(translate(&ranges, 0x100004000, 0x4001) == null);
    try testing.expect(translate(&ranges, std.math.maxInt(u64), 2) == null);
    try testing.expect(translate(ranges[0..55], 0x100004000, 4) == null);
    try testing.expectEqual(0x1000, Bar.decode(0x80000000, 0xfffff000).?.size);
    const bar = Bar.decode(0x10000400c, 0xffffffffffffc00c).?;
    try testing.expectEqual(0x100004000, bar.base);
    try testing.expectEqual(0x4000, bar.size);
    try testing.expect(Bar.decode(0x4001, 0xffffc001) == null);
    try testing.expect(Bar.decode(0, 0xfffff000) == null);
    try testing.expect(Bar.decode(0x1000, 0xffffc000) == null);
    try testing.expect(Bar.decode(0x80000000, 0xffffd000) == null);
    const region = Region{ .bar = 4, .offset = 0xfffffff0, .length = 0x1000 };
    try testing.expect(!region.fits(bar));
}

test "VirtIO PCI capabilities check length, alignment, cycles, and doorbell bounds" {
    var cfg: [256]u8 = @splat(0);
    cfg[6] = 0x10;
    cfg[0x34] = 0x40;
    for (0..4) |i| {
        const off = 0x40 + i * 20;
        cfg[off] = 9;
        cfg[off + 1] = if (i == 3) 0 else @intCast(off + 20);
        cfg[off + 2] = 20;
        cfg[off + 3] = @intCast(i + 1);
        cfg[off + 4] = 4;
        mem.writeInt(u32, cfg[off + 8 ..][0..4], @intCast(i * 4096), .little);
        mem.writeInt(u32, cfg[off + 12 ..][0..4], 4096, .little);
    }
    cfg[0x64] = 4;
    const caps = Capabilities.parse(&cfg, 8).?;
    try testing.expectEqual(4092, caps.doorbell(1023).?);
    try testing.expect(caps.doorbell(1024) == null);
    cfg[0x64] = 0;
    try testing.expectEqual(0, Capabilities.parse(&cfg, 8).?.doorbell(65535).?);
    for ([_][2]u8{ .{ 6, 0 }, .{ 0x34, 0xfc }, .{ 0x41, 0x40 }, .{ 0x41, 0x42 }, .{ 0x44, 6 }, .{ 0x48, 1 }, .{ 0x56, 16 }, .{ 0x64, 3 }, .{ 0x7d, 0x54 }, .{ 0x7e, 255 }, .{ 0x7f, 5 } }) |bad| {
        var broken = cfg;
        broken[bad[0]] = bad[1];
        try testing.expect(Capabilities.parse(&broken, 8) == null);
    }
    // Entropy has no device-specific configuration window. The common
    // registers, notification area and ISR remain mandatory for all drivers.
    cfg[0x69] = 0;
    try testing.expect(Capabilities.parse(&cfg, 0).?.device == null);
    try testing.expect(Capabilities.parse(&cfg, 8) == null);
    try testing.expect(Capabilities.parse(&cfg, 6) == null);
    cfg[0x55] = 0;
    try testing.expect(Capabilities.parse(&cfg, 0) == null);
}

test "PCI bridge paths stay within ancestors and exclude overlapping siblings" {
    var topology = Topology{ .buses = .{ .first = 4, .last = 24 } };
    const parent = Bdf{ .bus = 4, .slot = 4, .function = 0 };
    const sibling = Bdf{ .bus = 4, .slot = 7, .function = 0 };
    const child = Bdf{ .bus = 6, .slot = 1, .function = 0 };
    try testing.expectError(error.InvalidBridge, topology.attach(child, 6, 7, 7));
    try topology.attach(parent, 4, 6, 12);
    try topology.attach(child, 6, 9, 10);
    try testing.expectError(error.InvalidBridge, topology.attach(child, 6, 11, 13));
    try testing.expectError(error.InvalidBridge, topology.attach(child, 4, 9, 10));
    try testing.expectError(error.ConflictingBuses, topology.attach(sibling, 4, 5, 6));
    try testing.expectError(error.ConflictingBuses, topology.attach(sibling, 4, 10, 18));
    try topology.attach(sibling, 4, 13, 14);
    try testing.expectEqual(child, topology.upstream[9].?);
    try testing.expectEqual(parent, topology.upstream[6].?);
    try testing.expectEqual(sibling, topology.upstream[13].?);
}
