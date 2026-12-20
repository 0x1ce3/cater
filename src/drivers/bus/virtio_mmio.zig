//! Layer 3 VirtIO-MMIO discovery and split queues for coherent DMA.
//! The BSP maps each FDT slot once and negotiates features before handoff.
//! Only the owning driver may publish or consume descriptors after startup.

const std = @import("std");
const fdt = @import("fdt.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const time = @import("../../ke/time.zig");
const addr = @import("../../mm/addr.zig");
const kernel_space = @import("../../mm/kernel_space.zig");

/// Enumerates enabled, nonempty legacy and modern MMIO devices.
pub const Iterator = struct {
    tree: fdt.DeviceTree,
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
                .irq = self.tree.readFirstInterrupt(node),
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

const feature_version_1 = 1; // Bit 32 in the high word.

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
    config_low = 0x100,
    config_high = 0x104,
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

    fn setAddress(self: Registers, low: Register, high: Register, pa: addr.PhysAddr) void {
        self.write(low, @truncate(pa.value));
        self.write(high, @truncate(pa.value >> 32));
    }

    /// Resets the device and accepts only the requested low-word features.
    /// The caller resets status on any failure before DRIVER_OK.
    pub fn negotiate(regs: Registers, required: u32, forbidden: u32) !void {
        regs.write(.status, 0);
        const start_us = time.uptimeUs();
        while (regs.read(.status) != 0) {
            if (time.uptimeUs() -| start_us > 100_000) return error.ResetTimeout;
            Cpu.pause();
        }
        regs.write(.status, 1); // ACKNOWLEDGE
        regs.write(.status, 3); // DRIVER
        regs.write(.features_sel, 0);
        const features = regs.read(.features);
        if (features & forbidden != 0) return error.ReadOnly;
        if (features & required != required) return error.Unsupported;
        regs.write(.driver_features_sel, 0);
        regs.write(.driver_features, required);
        if (regs.modern) {
            regs.write(.features_sel, 1);
            if (regs.read(.features) & feature_version_1 == 0) return error.Unsupported;
            regs.write(.driver_features_sel, 1);
            regs.write(.driver_features, feature_version_1);
            regs.write(.status, 11); // FEATURES_OK
            if (regs.read(.status) & 8 == 0) return error.Unsupported;
        } else {
            regs.write(.page_size, addr.page_size);
        }
    }

    /// Checks queue capacity and ownership before any DMA pages go live.
    pub fn checkQueue(regs: Registers, index: u16) !void {
        regs.write(.queue_sel, index);
        if (regs.read(if (regs.modern) .queue_ready else .queue_pfn) != 0 or regs.read(.queue_max) < queue_size)
            return error.QueueUnavailable;
    }

    /// Publishes an initialized queue. The memory stays pinned after handoff.
    pub fn attach(regs: Registers, index: u16, comptime Layout: type, phys: addr.PhysAddr) void {
        regs.write(.queue_sel, index);
        Cpu.ioBarrier();
        regs.write(.queue_size, queue_size);
        if (regs.modern) {
            regs.setAddress(.desc_low, .desc_high, phys);
            regs.setAddress(.avail_low, .avail_high, phys.add(@offsetOf(Layout, "avail_flags")));
            regs.setAddress(.used_low, .used_high, phys.add(@offsetOf(Layout, "used_flags")));
            regs.write(.queue_ready, 1);
        } else {
            regs.write(.queue_align, addr.page_size);
            regs.write(.queue_pfn, @intCast(phys.toPfn()));
        }
    }

    /// Starts device processing once all queues and buffers are visible.
    pub fn ready(regs: Registers) void {
        regs.write(.status, if (regs.modern) 15 else 7);
    }

    /// Acknowledges pending used-buffer and configuration interrupts.
    pub fn acknowledge(regs: Registers) void {
        const irq = regs.read(.interrupt_status);
        if (irq != 0) regs.write(.interrupt_ack, irq);
    }
};

/// Shared ring capacity. Both devices use small, fixed, power-of-two queues.
pub const queue_size = 8;
/// Continue a descriptor chain at the specified next index.
pub const desc_next = 1;
/// The device can write the associated buffer.
pub const desc_write = 2;
const Descriptor = extern struct { address: u64, len: u32, flags: u16, next: u16 };
const Used = extern struct { id: u32, len: u32 };

/// Legacy MMIO requires page alignment for the used ring. Modern devices
/// receive separate physical addresses for all three regions.
pub fn SplitQueue(comptime Payload: type) type {
    return extern struct {
        desc: [queue_size]Descriptor,
        avail_flags: u16,
        avail_idx: u16,
        avail: [queue_size]u16,
        used_flags: u16 align(addr.page_size),
        used_idx: u16,
        used: [queue_size]Used,
        avail_event: u16,
        payload: Payload,

        /// Transfers a prepared descriptor chain to the device.
        pub fn publish(self: *@This(), head: u16) void {
            const idx = self.avail_idx;
            self.avail[idx % queue_size] = head;
            Cpu.memoryBarrier();
            self.avail_idx = idx +% 1;
            Cpu.ioBarrier();
        }

        /// Orders subsequent reads of completion records and DMA payloads.
        pub fn usedIndex(self: *@This()) u16 {
            const idx: *volatile u16 = &self.used_idx;
            const value = idx.*;
            Cpu.memoryBarrier();
            return value;
        }
    };
}
