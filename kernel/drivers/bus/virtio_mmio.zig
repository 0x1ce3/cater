//! Layer 3 VirtIO-MMIO discovery and register access for coherent DMA.
//! The BSP maps each FDT slot once and negotiates features before handoff.
//! Only the owning driver may publish or consume descriptors after startup.

const fdt = @import("fdt.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const addr = @import("../../memory/addr.zig");
const kernel_space = @import("../../memory/kernel_space.zig");

/// Enumerates enabled, nonempty legacy and modern MMIO devices.
pub const Iterator = struct {
    tree: fdt.DeviceTree,
    domain: @import("../irq/layout.zig").Routing,
    cursor: ?c_int = null,

    /// Skips unavailable slots without disturbing other device types.
    pub fn next(self: *Iterator) ?Registers {
        while (self.tree.nextCompatible(self.cursor, "virtio,mmio")) |node| {
            self.cursor = node;
            const range = self.tree.readFirstReg(node) catch continue;
            if (range.size < 0x108 or !range.phys_base.isAligned(4)) continue;
            var regs = Registers{
                .base = kernel_space.mapMmio(range.phys_base, 0x108) catch continue,
                .id = 0,
                .modern = false,
                .irq = self.tree.readInterrupt(node, self.domain),
            };
            if (regs.read(.magic) != 0x7472_6976) continue;
            const version = regs.read(.version);
            if (version != 1 and version != 2) continue;
            regs.id = regs.read(.device_id);
            if (regs.id == 0) continue;
            regs.modern = version == 2;
            return regs;
        }
        return null;
    }
};

/// VirtIO-MMIO transport registers and device-specific configuration words.
pub const Register = enum(u32) {
    magic = 0x00,
    version = 0x04,
    device_id = 0x08,
    features = 0x10,
    features_sel = 0x14,
    driver_features = 0x20,
    driver_features_sel = 0x24,
    page_size = 0x28,
    queue_sel = 0x30,
    queue_max = 0x34,
    queue_size = 0x38,
    queue_align = 0x3c,
    queue_pfn = 0x40,
    queue_ready = 0x44,
    notify = 0x50,
    interrupt_status = 0x60,
    interrupt_ack = 0x64,
    status = 0x70,
    desc_low = 0x80,
    desc_high = 0x84,
    avail_low = 0x90,
    avail_high = 0x94,
    used_low = 0xa0,
    used_high = 0xa4,
    config_generation = 0xfc,
};

/// One mapped transport. Queue selection is exclusive to BSP initialization.
pub const Registers = struct {
    id: u32,
    modern: bool,
    irq: ?u32,
    base: addr.VirtAddr,

    /// Completes the MMIO load before subsequent I/O and DMA accesses.
    pub fn read(self: Registers, reg: Register) u32 {
        const p: *volatile u32 = self.base.add(@backingInt(reg)).toPtr(u32);
        const value = p.*;
        Cpu.ioBarrier();
        return value;
    }

    /// Orders each register write before later accesses.
    pub fn write(self: Registers, reg: Register, value: u32) void {
        const p: *volatile u32 = self.base.add(@backingInt(reg)).toPtr(u32);
        p.* = value;
        Cpu.ioBarrier();
    }

    /// Programs a split 64-bit ring address before activation.
    pub fn setAddress(self: Registers, low: Register, high: Register, pa: addr.PhysAddr) void {
        self.write(low, @truncate(pa.value));
        self.write(high, @truncate(pa.value >> 32));
    }
};
