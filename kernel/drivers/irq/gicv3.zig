//! Layer 3 GICv3 distributor and redistributor control. The BSP validates
//! affinity and register extents before releasing APs. Each CPU enables its
//! private interrupts locally. Only the boot CPU changes SPI routes.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const percpu = @import("../../core/percpu.zig");
const kernel = @import("../../memory/kernel_space.zig");
const fdt = @import("../bus/fdt.zig");
const Probe = @import("discovery.zig").Probe;

const its = @import("its.zig");
const rd_stride = 0x20000;
const private_base = 0x10000;
const group = 0x80;
const set_enable = 0x100;
const clear_enable = 0x180;
const clear_pending = 0x280;
const priorities = 0x400;
const config = 0xc00;
const routes = 0x6000;

/// Validate the two GIC register regions and the virtual timer PPI.
pub fn discover(tree: fdt.DeviceTree) ?Probe {
    const node = tree.nextCompatible(null, "arm,gic-v3") orelse return null;
    const handle = tree.single(node, "phandle") orelse return null;
    if (handle == 0 or handle == 0xffffffff or tree.getProperty(node, "interrupt-controller") == null or
        tree.single(node, "#interrupt-cells") != 3 or (tree.single(node, "#redistributor-regions") orelse 1) != 1) return null;
    const address_cells = tree.single(node, "#address-cells") orelse 0;
    if (address_cells > 2 or tree.getProperty(node, "redistributor-stride") != null) return null;
    const dist = tree.readReg(node, 0) catch return null;
    const redist = tree.readReg(node, 1) catch return null;
    if (dist.size < 65536 or redist.size < rd_stride * percpu.totalCount()) return null;
    for ([_]fdt.RegRange{ dist, redist }) |reg| {
        if (!reg.phys_base.isAligned(65536) or reg.size > std.math.maxInt(u64) - reg.phys_base.value) return null;
    }
    const timer = tree.nextCompatible(null, "arm,armv8-timer") orelse return null;
    const spec = tree.getProperty(timer, "interrupts") orelse return null;
    if (spec.len < 36 or std.mem.readInt(u32, spec[24..28], .big) != 1) return null;
    const ppi = std.mem.readInt(u32, spec[28..32], .big);
    if (ppi >= 16 or std.mem.readInt(u32, spec[32..36], .big) & 15 != 4) return null;
    var probe: Probe = .{
        .kind = .gicv3,
        .reg = dist,
        .redistributor = redist,
        .timer = @intCast(16 + ppi),
        .translation = its.Resource.discover(tree, node),
        .domain = .{ .phandle = handle, .cells = 3, .sources = 1019, .address_cells = @intCast(address_cells) },
    };
    var cursor: ?c_int = null;
    while (tree.nextCompatible(cursor, "virtio,mmio")) |dev| {
        cursor = dev;
        const id = tree.readInterrupt(dev, probe.domain) orelse continue;
        const irq = tree.getProperty(dev, "interrupts") orelse continue;
        if (std.mem.readInt(u32, irq[8..12], .big) == 1) probe.edge.set(id);
    }
    return probe;
}

fn bit(id: u32) u32 {
    return @as(u32, 1) << @as(u5, @truncate(id));
}

/// Bind register access to the platform mapper and ICC operations to the HAL.
pub fn Gic(comptime Registers: type, comptime Interface: type) type {
    return struct {
        const Self = @This();
        dist: Registers,
        redist: Registers,
        timer: u32,
        service: ?its.Its(Registers) = null,

        /// Match redistributors by MPIDR affinity, independent of firmware CPU order.
        pub fn init(dist: Registers, probe: *Probe) !Self {
            const range = probe.redistributor orelse return error.MissingRedistributor;
            const count = percpu.totalCount();
            const rd: Registers = .{ .base = try kernel.mapMmio(range.phys_base, count * rd_stride) };
            for (0..count) |cpu| {
                const mpidr = percpu.byId(@intCast(cpu)).arch_id;
                if (mpidr & 0xff >= 16) return error.UnsupportedAffinity;
                const affinity: u32 = @truncate((mpidr & 0xff_ffff) | ((mpidr >> 8) & 0xff00_0000));
                for (0..count) |index| {
                    const base = index * rd_stride;
                    if (rd.read(base + 0xc) == affinity) {
                        probe.contexts[cpu] = @intCast(index);
                        break;
                    }
                    if (rd.read(base + 8) & 0x10 != 0) return error.MissingRedistributor;
                } else return error.MissingRedistributor;
            }
            const limit = @min(((dist.read(4) & 31) + 1) * 32, 1020);
            if (limit <= 32) return error.MissingInterrupts;
            probe.domain.sources = @intCast(limit - 1);
            dist.write(0, 0);
            try waitClear(dist, 0, 1 << 31);
            var id: u32 = 32;
            while (id < limit) : (id += 32) {
                const bank = (id / 32) * 4;
                dist.write(clear_enable + bank, 0xffffffff);
                dist.write(clear_pending + bank, 0xffffffff);
                dist.write(group + bank, 0xffffffff);
            }
            try waitClear(dist, 0, 1 << 31);
            // Enable affinity routing before programming the 64-bit IROUTERs.
            dist.write(0, 0x12);
            try waitClear(dist, 0, 1 << 31);
            id = 32;
            while (id < limit) : (id += 16) {
                var triggers: u32 = 0;
                for (0..16) |i| {
                    if (probe.edge.isSet(id + i)) triggers |= @as(u32, 2) << @intCast(2 * i);
                }
                dist.write(config + (id / 16) * 4, triggers);
            }
            return .{ .dist = dist, .redist = rd, .timer = probe.timer.? };
        }

        fn waitClear(regs: Registers, offset: usize, mask: u32) !void {
            for (0..1000000) |_| {
                if (regs.read(offset) & mask == 0) return;
                hal.Cpu.pause();
            }
            return error.ControllerTimeout;
        }

        /// Wake the local redistributor and unmask just the scheduler and clock.
        pub fn initHart(self: Self, index: u16) void {
            const base = @as(usize, index) * rd_stride;
            const rd = self.redist;
            rd.write(base + 0x14, rd.read(base + 0x14) & ~@as(u32, 2));
            waitClear(rd, base + 0x14, 4) catch @panic("GIC redistributor asleep");
            const sgi = base + private_base;
            rd.write(sgi + clear_enable, 0xffffffff);
            waitClear(rd, base, 8) catch @panic("GIC redistributor busy");
            rd.write(sgi + group, 0xffffffff);
            for (0..8) |i| rd.write(sgi + priorities + i * 4, 0x80808080);
            rd.write(sgi + set_enable, bit(self.timer) | bit(Interface.ipi));
        }

        /// Attach only after the boot CPU's redistributor has left sleep.
        pub fn initMessages(self: *Self, probe: *Probe) !void {
            const resource = probe.translation orelse return;
            const offset = @as(usize, probe.contexts[percpu.currentCpuId()]) * rd_stride;
            const phys = probe.redistributor.?.phys_base.add(offset);
            self.service = try its.Its(Registers).init(resource, self.redist, offset, phys);
            probe.lpi_limit = its.last;
        }

        /// Route the masked SPI to the requesting CPU and enable its group.
        pub fn enable(self: *Self, _: u16, id: u32, priority: u32) void {
            if (id >= its.first) return self.service.?.setEnabled(id, true);
            std.debug.assert(id >= 32);
            self.dist.write64(routes + id * 8, percpu.current().arch_id & 0xff00ffffff);
            const offset = priorities + (id & ~@as(u32, 3));
            const shift: u5 = @intCast((id & 3) * 8);
            const old = self.dist.read(offset);
            self.dist.write(offset, (old & ~(@as(u32, 255) << shift)) | ((0xb0 - 16 * priority) << shift));
            self.dist.write(set_enable + (id / 32) * 4, bit(id));
        }

        /// Mask a wired device interrupt at the distributor.
        pub fn disable(self: *Self, _: u16, id: u32) void {
            if (id >= its.first) return self.service.?.setEnabled(id, false);
            self.dist.write(clear_enable + (id / 32) * 4, bit(id));
        }

        /// Acknowledge one private or shared interrupt.
        pub fn claim(_: Self, _: u16) ?u32 {
            return Interface.claim();
        }

        /// Release the active priority after servicing the source.
        pub fn complete(_: Self, _: u16, id: u32) void {
            Interface.complete(id);
        }
    };
}
