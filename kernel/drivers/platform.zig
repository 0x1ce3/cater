//! Layer 3 boot-time platform discovery. Only the BSP constructs the board,
//! calibrates clocks and maps registers. Runtime devices retain their own
//! mappings and a stable RTC context before any secondary is released.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const BootInfo = @import("../boot/boot_info.zig").BootInfo;
const log = @import("../core/diagnostics/log.zig");
const percpu = @import("../core/percpu.zig");
const mm_kernel = @import("../memory/kernel_space.zig");
const mm_slab = @import("../memory/slab.zig");
const fdt = @import("bus/fdt.zig");
const pci = @import("bus/pci.zig");
const acpi = @import("bus/acpi.zig");
const q35 = @import("bus/q35.zig");
const interrupts = @import("irq/platform.zig");
const serial = @import("serial/console.zig");
const sifive_test = @import("system/sifive_test.zig");
const Clock = @import("system/rtc.zig").Device;

/// Borrowed until device enumeration finishes. The CMOS instance remains
/// in the BSP's permanent boot frame like the scheduler services.
pub const Board = struct {
    tree: ?fdt.DeviceTree = null,
    frequency: u64,
    probe: ?interrupts.Probe = null,
    pc: ?acpi.Resources = null,
    bridge: q35.Root = .{},
    cmos: @import("system/cmos.zig").Clock = .{ .century = 0 },

    /// The FDT must stay mapped across the transition to the kernel root.
    pub fn discover(info: *const BootInfo) Board {
        var board: Board = .{ .frequency = hal.Time.frequency() };
        if (info.dtb_phys) |phys| {
            const dt = fdt.DeviceTree.initFromPhys(phys) catch |err| {
                log.err(.fdt, "Failed to validate DTB at 0x{x:0>16}: {s}", .{ phys.value, @errorName(err) });
                return board;
            };
            board.tree = dt;
            log.info(.fdt, "Validated DTB at phys=0x{x:0>16} ({d} bytes)", .{ phys.value, dt.total_size });
            if (dt.readTimebaseFrequency()) |hz| board.frequency = hz;
            board.probe = @import("irq/discovery.zig").discover(dt);
            discoverFinisher(dt);
        }
        return board;
    }

    /// ACPI discovery runs only once the kernel direct map covers the tables.
    pub fn activate(self: *Board, info: *const BootInfo) !void {
        if (hal.LocalApic != void) {
            const pc = try acpi.discover(info);
            self.pc = pc;
            self.bridge = try q35.discover(pc.dsdt);
            try pc.validateMmio(info.memory_map, self.bridge.windows[0..self.bridge.count]);
            self.cmos.century = pc.century;
            @import("system/power.zig").install(pc.control, self.bridge.sleep_type);
            // The legacy PIC must never deliver a second copy of an ISA input.
            hal.Port.write(u8, 0x21, 0xff);
            hal.Port.write(u8, 0xa1, 0xff);
            try calibrate(pc);
            self.frequency = hal.Time.frequency();
            log.info(.hal, "ACPI PM timer calibrated TSC at {d} Hz", .{self.frequency});
            self.probe = .{
                .kind = .ioapic,
                .domain = .{},
                .reg = .{ .phys_base = pc.io, .size = 4096 },
                .lapic = pc.local,
            };
            for (info.cpu_descriptors, 0..) |cpu, index| {
                if (index == percpu.max_cpus) break;
                self.probe.?.contexts[index] = @intCast(cpu.arch_id);
            }
        }
        try activateDevices(self.tree, self.probe);
    }

    /// Preserve the same enumeration and resource planner for both handoffs.
    pub fn pciHost(self: *const Board, allocator: std.mem.Allocator) ?pci.Host {
        if (self.tree) |dt| return pci.Host.discover(dt, allocator, interrupts.routing());
        const pc = self.pc orelse return null;
        const windows = allocator.dupe(@import("bus/pci_layout.zig").Window, self.bridge.windows[0..self.bridge.count]) catch return null;
        log.info(.pci, "PCIe ECAM at 0x{x}, buses {d}-{d}", .{ pc.ecam.value, pc.buses.first, pc.buses.last });
        return .{
            .allocator = allocator,
            .ecam = pc.ecam,
            .topology = .{ .buses = pc.buses },
            .windows = windows,
            .routes = .{ .pins = &self.bridge.pins },
        };
    }

    /// Bind one read-only wall clock according to available firmware resources.
    pub fn clock(self: *Board, info: *const BootInfo) ?Clock {
        if (hal.Port != void and self.pc != null) return self.cmos.device();
        const dt = self.tree orelse return null;
        return @import("system/goldfish_rtc.zig").probe(dt) orelse
            @import("system/pl031.zig").probe(dt) orelse
            @import("system/firmware_clock.zig").probe(info.firmware_clock);
    }
};

fn calibrate(pc: acpi.Resources) !void {
    const base = try mm_kernel.mapMmio(pc.local, 4096);
    const hz = 3_579_545;
    hal.LocalApic.beginCalibration(base);
    const start = hal.Time.readCounter();
    const first: u24 = @truncate(hal.Port.read(u32, pc.timer));
    for (0..1_000_000) |_| {
        const now: u24 = @truncate(hal.Port.read(u32, pc.timer));
        const ticks = now -% first;
        if (ticks >= hz / 50) {
            return hal.LocalApic.finishCalibration(hz, ticks, hal.Time.readCounter() - start);
        }
        hal.Cpu.pause();
    }
    return error.UnresponsivePmTimer;
}

fn discoverFinisher(dt: fdt.DeviceTree) void {
    const test_compat = [_][:0]const u8{ "sifive,test1", "sifive,test0" };
    if (dt.findFirstCompatible(&test_compat)) |node| {
        if (dt.readFirstReg(node)) |reg| {
            sifive_test.primary = sifive_test.SifiveTest.discover(reg.phys_base, reg.size);
            log.info(.fdt, "Discovered SiFive Test device phys=0x{x:0>16} size=0x{x}", .{
                reg.phys_base.value,
                reg.size,
            });
        } else |_| {}
    }
}

fn activateDevices(tree: ?fdt.DeviceTree, irq_probe: ?interrupts.Probe) !void {
    if (tree) |dt| {
        const domain = if (irq_probe) |probe| probe.domain else @as(@import("bus/irq_layout.zig").Routing, .{});
        if (try serial.activate(dt, domain)) |name| {
            log.setSerialSink(serial.writeByte);
            if (@hasDecl(hal.Console, "drain")) hal.Console.drain(serial.writeByte);
            log.info(.fdt, "Activated MMIO {s} UART", .{name});
        }
    }
    if (sifive_test.primary.discovered) {
        const va = try mm_kernel.mapMmio(sifive_test.primary.phys_base, sifive_test.primary.mmio_size);
        sifive_test.primary.activateMmio(va);
        log.info(.fdt, "Activated MMIO SiFive Test Finisher at virt=0x{x:0>16}", .{va.value});
    }
    if (irq_probe) |probe| {
        const resolved = interrupts.activate(probe, mm_slab.allocator()) catch |err| {
            log.err(.irq, "Cannot activate {s} ({s})", .{ probe.kind.name(), @errorName(err) });
            return;
        };
        const cpu = percpu.current();
        const hart: u32 = @intCast(cpu.arch_id);
        log.info(.irq, "IRQ controller {s} sources={d} cpus={d} hart={d} context={d} messages={d}", .{
            resolved.kind.name(),    resolved.domain.sources, percpu.totalCount(), hart, resolved.contexts[cpu.cpu_id],
            resolved.messageLimit(),
        });
        if (serial.enableRx()) |uart_irq| {
            interrupts.controller().?.enableIrq(hart, uart_irq, 1, .serial);
            log.info(.irq, "Enabled UART RX interrupt IRQ {d} on BSP hart {d}", .{ uart_irq, hart });
        }
    } else log.warn(.irq, "No supported supervisor interrupt controller", .{});
}
