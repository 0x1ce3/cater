//! Layer 3 PCIe discovery on a generic FDT ECAM host. The BSP completes
//! enumeration and verifies every MMIO decoder before binding any driver.
//! Other CPUs can only read an immutable, address-free inventory.

const std = @import("std");
const addr = @import("../../mm/addr.zig");
const kernel = @import("../../mm/kernel_space.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const log = @import("../../ke/log.zig");
const fdt = @import("fdt.zig");
const layout = @import("pci_layout.zig");
const planner = @import("pci_resources.zig");
const config_io = @import("pci_config.zig");
const native = @import("../../abi/native.zig");
const Bdf = layout.Bdf;
const bus_bytes = 1 << 20;

const Entry = struct {
    info: native.PciInfo,
    resources: native.PciResources = .{},
};

const Inventory = std.ArrayList(Entry);
var published = std.atomic.Value(?*const Inventory).init(null);

fn record(index: u64) ?*const Entry {
    const entries = published.load(.acquire) orelse return null;
    if (index >= entries.items.len) return null;
    return &entries.items[@intCast(index)];
}

/// Look up an immutable boot snapshot without issuing live configuration I/O.
pub fn info(index: u64) ?native.PciInfo {
    return (record(index) orelse return null).info;
}

/// Retrieve resource sizes and ownership without exposing MMIO addresses.
pub fn resources(index: u64) ?native.PciResources {
    return (record(index) orelse return null).resources;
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
    bars: [6]?layout.Bar,

    /// Reads conventional configuration space only, using aligned accesses.
    pub fn snapshot(self: Endpoint, buf: *[256]u8) void {
        for (0..64) |i| {
            std.mem.writeInt(u32, buf[i * 4 ..][0..4], self.config.read(u32, i * 4), .little);
        }
    }
};

const Function = struct {
    config: Access,
    location: Bdf,
    entry: Entry,
    bars: [6]?layout.Bar = @splat(null),

    fn include(self: *Function, resource: planner.Resource) void {
        const report = &self.entry.resources;
        switch (resource.kind) {
            .bar => {
                const bit = @as(u8, 1) << @intCast(resource.slot);
                report.bars[resource.slot] = resource.bytes;
                if (resource.wide) report.wide |= bit;
                if (resource.prefetch) report.prefetch |= bit;
                if (resource.changed()) report.assigned |= bit;
                if (resource.span == null) report.pending |= bit;
                self.bars[resource.slot] = resource.bar();
            },
            .bridge => {
                const size = if (resource.span) |span| span.length() else 0;
                if (resource.prefetch) {
                    report.prefetch_window = size;
                    if (resource.wide) report.flags |= native.PciResources.prefetch_wide;
                    if (resource.changed()) report.flags |= native.PciResources.prefetch_changed;
                } else {
                    report.memory_window = size;
                    if (resource.changed()) report.flags |= native.PciResources.memory_changed;
                }
            },
            .rom => report.rom = resource.span.?.length(),
        }
    }
};

/// One generic ECAM host. Boot-private configuration data is released
/// after the last driver receives its validated snapshot.
pub const Host = struct {
    ecam: addr.PhysAddr,
    topology: layout.Topology,
    ranges: []const u8,
    interrupt_map: []const u8,
    interrupt_mask: []const u8,
    plic: u32,
    allocator: std.mem.Allocator,
    devices: std.ArrayList(Function) = .empty,
    cursor: usize = 0,
    available: bool = false,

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
            .topology = .{ .buses = buses },
            .ranges = dt.getProperty(node, "ranges") orelse return null,
            .interrupt_map = dt.getProperty(node, "interrupt-map") orelse &.{},
            .interrupt_mask = dt.getProperty(node, "interrupt-map-mask") orelse &.{},
            .plic = phandle,
        };
    }

    /// Publish the same index order for both native inventory calls and
    /// discard private MMIO addresses before the BSP starts other CPUs.
    pub fn publish(self: *Host) void {
        defer self.devices.deinit(self.allocator);
        const result = self.allocator.create(Inventory) catch return;
        result.* = Inventory.initCapacity(self.allocator, self.devices.items.len) catch {
            self.allocator.destroy(result);
            return;
        };
        for (self.devices.items) |device| result.appendAssumeCapacity(device.entry);
        published.store(result, .release);
    }

    fn route(self: *const Host, location: Bdf, interrupt_pin: u8) ?u32 {
        if (interrupt_pin < 1 or interrupt_pin > 4) return null;
        var bdf = location;
        var pin = interrupt_pin;
        while (self.topology.upstream[bdf.bus]) |bridge| {
            pin = (pin - 1 + bdf.slot) % 4 + 1;
            bdf = bridge;
        }
        return layout.route(self.interrupt_map, self.interrupt_mask, self.plic, bdf, pin);
    }

    fn scan(self: *Host) !void {
        const buses = self.topology.buses;
        var bus: u16 = buses.first;
        while (bus <= buses.last) : (bus += 1) {
            if (bus != buses.first and self.topology.upstream[bus] == null) continue;
            const base = self.ecam.add(@as(u64, bus - buses.first) * bus_bytes);
            const current = try kernel.mapMmio(base, bus_bytes);
            var devfn: u16 = 0;
            while (devfn < 256) {
                const bdf = Bdf{ .bus = @intCast(bus), .slot = @intCast(devfn >> 3), .function = @truncate(devfn) };
                const cfg = Access{ .base = current.add(bdf.offset(bdf.bus)) };
                const id = cfg.read(u32, 0);
                const present = id & 0xffff != 0xffff and id & 0xffff != 0;
                const header = if (present) cfg.read(u8, 0x0e) else 0;
                devfn += if (bdf.function == 0 and header & 0x80 == 0) @as(u16, 8) else 1;
                if (!present) continue;
                log.info(.pci, "{x:0>2}:{x:0>2}.{d} {x:0>4}:{x:0>4}", .{ bdf.bus, bdf.slot, bdf.function, id & 0xffff, id >> 16 });
                const class = cfg.read(u32, 8);
                var entry = Entry{ .info = .{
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
                    .irq = self.route(bdf, cfg.read(u8, 0x3d)) orelse 0,
                } };
                if (entry.info.header_type == 1) {
                    const secondary = cfg.read(u8, 0x19);
                    const last = cfg.read(u8, 0x1a);
                    try self.topology.attach(bdf, cfg.read(u8, 0x18), secondary, last);
                    entry.resources.secondary = secondary;
                    entry.resources.subordinate = last;
                }
                try self.devices.append(self.allocator, .{ .config = cfg, .location = bdf, .entry = entry });
            }
        }
    }

    fn collect(self: *Host, list: *std.ArrayList(planner.Resource)) !void {
        for (self.devices.items, 0..) |device, i| {
            const entry = device.entry;
            if (entry.info.header_type > 1) return error.UnknownHeader;
            var measured: [7]planner.Resource = undefined;
            const rows = try config_io.measure(device.config, i, entry.info.bus, entry.info.header_type == 1, entry.resources.secondary, self.ranges, &measured);
            try list.appendSlice(self.allocator, rows);
        }
    }

    /// Enumerate and reserve all memory resources before any driver can
    /// enable bus mastering. Firmware-owned assignments never move.
    pub fn prepare(self: *Host, comptime pci_assignment: bool) !void {
        try self.scan();
        if (pci_assignment) try @import("pci_fixture.zig").clear(self.devices.items);
        var windows: std.ArrayList(layout.Window) = .empty;
        defer windows.deinit(self.allocator);
        if (self.ranges.len % 28 != 0) return error.InvalidWindow;
        var pos: usize = 0;
        while (pos < self.ranges.len) : (pos += 28) {
            if (try layout.Window.parse(self.ranges[pos..][0..28])) |w| try windows.append(self.allocator, w);
        }
        var list: std.ArrayList(planner.Resource) = .empty;
        defer list.deinit(self.allocator);
        try self.collect(&list);
        const plan = planner.Plan{
            .root = self.topology.buses.first,
            .windows = windows.items,
            .resources = list.items,
        };
        plan.prepare() catch |err| switch (err) {
            error.NoSpace => {
                // Keep usable firmware resources if no complete assignment
                // exists. A driver may only claim an already routed BAR.
                if (!plan.firmwareRouted()) return err;
                log.warn(.pci, "PCI memory exhausted, keeping firmware assignments", .{});
            },
            else => return err,
        };
        config_io.commit(self.allocator, self.devices.items, list.items) catch |err| {
            plan.reset();
            if (err != error.WriteRejected or !plan.firmwareRouted()) return err;
            for (self.devices.items) |device| {
                if (device.entry.info.header_type == 1 and device.config.read(u16, 4) & 2 == 0) return err;
            }
            log.warn(.pci, "PCI resource update rolled back", .{});
        };
        var assigned: usize = 0;
        var bridges: usize = 0;
        var pending: usize = 0;
        for (list.items) |res| {
            self.devices.items[res.owner].include(res);
            if (res.kind == .bar and res.span == null) pending += 1;
            if (res.changed()) {
                if (res.kind == .bar) assigned += 1 else bridges += 1;
            }
        }
        for (self.devices.items) |*device| device.entry.resources.flags |= native.PciResources.valid;
        log.info(.pci, "PCI memory assigned={d} windows={d} pending={d}", .{ assigned, bridges, pending });
        self.available = true;
    }

    /// Return a type-0 endpoint only after global resource validation.
    pub fn next(self: *Host) ?Endpoint {
        if (!self.available) return null;
        while (self.cursor < self.devices.items.len) {
            const f = &self.devices.items[self.cursor];
            self.cursor += 1;
            if (f.entry.info.header_type != 0 or f.entry.resources.pending != 0) continue;
            const irq = f.entry.info.irq;
            return .{
                .config = f.config,
                .location = f.location,
                .vendor = f.entry.info.vendor,
                .device = f.entry.info.device,
                .irq = if (irq == 0) null else irq,
                .ranges = self.ranges,
                .bars = f.bars,
            };
        }
        return null;
    }
};
