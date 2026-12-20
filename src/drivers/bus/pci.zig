//! Layer 3 PCIe enumeration on a generic FDT ECAM host. Only the BSP walks
//! firmware-configured buses. BAR probes temporarily disable decoding and
//! restore all configuration words before the driver takes ownership.

const std = @import("std");
const addr = @import("../../mm/addr.zig");
const kernel = @import("../../mm/kernel_space.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const log = @import("../../ke/log.zig");
const fdt = @import("fdt.zig");
const layout = @import("pci_layout.zig");
const PciInfo = @import("../../abi/native.zig").PciInfo;
const Bdf = layout.Bdf;
const bus_bytes = 1 << 20;

const Inventory = std.ArrayList(PciInfo);
var published = std.atomic.Value(?*const Inventory).init(null);

/// Looks up an immutable boot snapshot without issuing live configuration I/O.
pub fn info(index: u64) ?PciInfo {
    const entries = published.load(.acquire) orelse return null;
    if (index >= entries.items.len) return null;
    return entries.items[@intCast(index)];
}

/// Ordered PCI configuration and BAR access. The caller verifies alignment
/// and bounds before selecting a register of the specified width.
pub const Access = struct {
    base: addr.VirtAddr,

    /// Reads an aligned hardware register.
    pub fn read(self: Access, comptime T: type, offset: u64) T {
        const ptr: *const volatile T = self.base.add(offset).toPtr(T);
        const value = ptr.*;
        Cpu.ioBarrier();
        return value;
    }

    /// Writes exactly one register, leaving adjacent status bits untouched.
    pub fn write(self: Access, comptime T: type, offset: u64, value: T) void {
        const ptr: *volatile T = self.base.add(offset).toPtr(T);
        ptr.* = value;
        Cpu.ioBarrier();
    }
};

/// A type-0 function on a firmware-configured bus. The configuration page
/// remains mapped while the driver owns this function.
pub const Endpoint = struct {
    config: Access,
    location: Bdf,
    vendor: u16,
    device: u16,
    irq: ?u32,
    ranges: []const u8,

    /// Reads conventional configuration space only, using aligned accesses.
    pub fn snapshot(self: Endpoint, buf: *[256]u8) void {
        for (0..64) |i| {
            std.mem.writeInt(u32, buf[i * 4 ..][0..4], self.config.read(u32, i * 4), .little);
        }
    }

    /// Measures assigned memory BARs without relocating firmware resources.
    /// High halves of 64-bit BARs and I/O BARs are never returned as regions.
    pub fn memoryBars(self: Endpoint) [6]?layout.Bar {
        const cfg = self.config;
        const command = cfg.read(u16, 4);
        cfg.write(u16, 4, command & ~@as(u16, 7));
        defer cfg.write(u16, 4, command);
        var bars: [6]?layout.Bar = @splat(null);
        var i: usize = 0;
        while (i < 6) : (i += 1) {
            const off = 0x10 + i * 4;
            const low = cfg.read(u32, off);
            const wide = low & 7 == 4;
            if (low & 7 != 0 and !wide) continue;
            if (wide and i == 5) break;
            const high: u64 = if (wide) cfg.read(u32, off + 4) else 0;
            if (low & 0xfffffff0 != 0 or high != 0) {
                cfg.write(u32, off, 0xffffffff);
                if (wide) cfg.write(u32, off + 4, 0xffffffff);
                const mask_low = cfg.read(u32, off);
                const mask_high: u64 = if (wide) cfg.read(u32, off + 4) else 0;
                if (wide) cfg.write(u32, off + 4, @intCast(high));
                cfg.write(u32, off, low);
                bars[i] = layout.Bar.decode(high << 32 | low, mask_high << 32 | mask_low);
            }
            if (wide) i += 1;
        }
        return bars;
    }
};

/// Boot-time iterator for a generic ECAM domain. A bridge records the
/// upstream BDF for its secondary bus, avoiding recursion on the boot stack.
pub const Host = struct {
    ecam: addr.PhysAddr,
    buses: layout.BusRange,
    ranges: []const u8,
    interrupt_map: []const u8,
    interrupt_mask: []const u8,
    plic: u32,
    upstream: [256]?Bdf = @splat(null),
    bus: u16,
    current: ?addr.VirtAddr = null,
    devfn: u16 = 0,
    allocator: std.mem.Allocator,
    inventory: ?Inventory = .empty,

    /// Discovers the first enabled generic PCIe host on the QEMU platform.
    pub fn discover(dt: fdt.DeviceTree, allocator: std.mem.Allocator) ?Host {
        const node = dt.nextCompatible(null, "pci-host-ecam-generic") orelse return null;
        if (dt.readU32Property(node, "#address-cells") != 3 or dt.readU32Property(node, "#size-cells") != 2 or
            dt.readU32Property(node, "#interrupt-cells") != 1) return null;
        const reg = dt.readFirstReg(node) catch return null;
        const buses = layout.BusRange.parse(dt.getProperty(node, "bus-range") orelse return null, reg.size) orelse return null;
        if (!reg.phys_base.isAligned(bus_bytes) or reg.phys_base.value > std.math.maxInt(u64) - reg.size) return null;
        const controller = dt.findFirstCompatible(&.{ "riscv,plic0", "sifive,plic-1.0.0" });
        const phandle = if (controller) |c| blk: {
            if ((dt.readU32Property(c, "#address-cells") orelse 0) != 0 or
                dt.readU32Property(c, "#interrupt-cells") != 1) break :blk 0;
            break :blk dt.readU32Property(c, "phandle") orelse 0;
        } else 0;
        log.info(.pci, "PCIe ECAM at 0x{x}, buses {d}-{d}", .{ reg.phys_base.value, buses.first, buses.last });
        return .{
            .allocator = allocator,
            .ecam = reg.phys_base,
            .buses = buses,
            .bus = buses.first,
            .ranges = dt.getProperty(node, "ranges") orelse return null,
            .interrupt_map = dt.getProperty(node, "interrupt-map") orelse &.{},
            .interrupt_mask = dt.getProperty(node, "interrupt-map-mask") orelse &.{},
            .plic = phandle,
        };
    }

    /// The BSP publishes the complete inventory once, before starting APs.
    /// A failed diagnostics allocation must not prevent device discovery.
    pub fn publish(self: *Host) void {
        var entries = self.inventory orelse return;
        self.inventory = null;
        const result = self.allocator.create(Inventory) catch {
            entries.deinit(self.allocator);
            return;
        };
        result.* = entries;
        published.store(result, .release);
    }

    fn route(self: *const Host, location: Bdf, interrupt_pin: u8) ?u32 {
        if (interrupt_pin < 1 or interrupt_pin > 4) return null;
        var bdf = location;
        var pin = interrupt_pin;
        while (self.upstream[bdf.bus]) |bridge| {
            pin = (pin - 1 + bdf.slot) % 4 + 1;
            bdf = bridge;
        }
        return layout.route(self.interrupt_map, self.interrupt_mask, self.plic, bdf, pin);
    }

    /// Scans populated functions and follows only configured PCI bridges.
    pub fn next(self: *Host) ?Endpoint {
        while (self.bus <= self.buses.last) : (self.bus += 1) {
            if (self.bus != self.buses.first and self.upstream[self.bus] == null) continue;
            if (self.current == null) {
                const base = self.ecam.add(@as(u64, self.bus - self.buses.first) * bus_bytes);
                self.current = kernel.mapMmio(base, bus_bytes) catch continue;
                self.devfn = 0;
            }
            while (self.devfn < 256) {
                const bdf = Bdf{ .bus = @intCast(self.bus), .slot = @intCast(self.devfn >> 3), .function = @truncate(self.devfn) };
                const cfg = Access{ .base = self.current.?.add(bdf.offset(bdf.bus)) };
                const id = cfg.read(u32, 0);
                const present = id & 0xffff != 0xffff and id & 0xffff != 0;
                const header = if (present) cfg.read(u8, 0x0e) else 0;
                self.devfn += if (bdf.function == 0 and header & 0x80 == 0) @as(u16, 8) else 1;
                if (!present) continue;
                log.info(.pci, "{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4}", .{ bdf.bus, bdf.slot, bdf.function, id & 0xffff, id >> 16 });
                const irq = self.route(bdf, cfg.read(u8, 0x3d));
                if (self.inventory) |*entries| {
                    const class = cfg.read(u32, 8);
                    entries.append(self.allocator, .{
                        .vendor = @truncate(id),
                        .device = @truncate(id >> 16),
                        .bus = bdf.bus,
                        .slot = bdf.slot,
                        .function = bdf.function,
                        .class_code = @truncate(class >> 24),
                        .subclass = @truncate(class >> 16),
                        .prog_if = @truncate(class >> 8),
                        .revision = @truncate(class),
                        .header_type = header & 0x7f,
                        .irq = irq orelse 0,
                    }) catch {
                        entries.deinit(self.allocator);
                        self.inventory = null;
                        log.warn(.pci, "PCI inventory unavailable", .{});
                    };
                }
                if (header & 0x7f == 1) {
                    const secondary = cfg.read(u8, 0x19);
                    const last = cfg.read(u8, 0x1a);
                    if (secondary > self.bus and secondary <= last and last <= self.buses.last and self.upstream[secondary] == null)
                        self.upstream[secondary] = bdf;
                    continue;
                }
                if (header & 0x7f != 0) continue;
                return .{
                    .config = cfg,
                    .location = bdf,
                    .vendor = @truncate(id),
                    .device = @truncate(id >> 16),
                    .irq = irq,
                    .ranges = self.ranges,
                };
            }
            self.current = null;
        }
        return null;
    }
};
