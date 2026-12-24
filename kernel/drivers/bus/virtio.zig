//! Layer 3 VirtIO transport for block, network and entropy queues.
//! Initialization runs on the BSP. Owners serialize submissions and
//! completions, with an independent interrupt acknowledgement path.

const mmio = @import("virtio_mmio.zig");
const pci = @import("virtio_pci.zig");
const Cpu = @import("../../hal/hal.zig").Cpu;
const time = @import("../../core/time.zig");
const addr = @import("../../memory/addr.zig");

/// A transport owns the register mapping and all negotiated queue addresses.
pub const Registers = union(enum) {
    mmio: mmio.Registers,
    pci: pci.Registers,

    /// Human-readable transport used by diagnostics and QEMU verification.
    pub fn name(self: *const Registers) []const u8 {
        return switch (self.*) {
            .mmio => |m| if (m.modern) "MMIO v2" else "MMIO v1",
            .pci => "PCI",
        };
    }

    /// Modern devices require VERSION_1 and full-width queue addresses.
    pub fn modern(self: *const Registers) bool {
        return switch (self.*) {
            .mmio => |m| m.modern,
            .pci => true,
        };
    }

    fn status(self: *const Registers) u32 {
        return switch (self.*) {
            .mmio => |m| m.read(.status),
            .pci => |*p| p.status(),
        };
    }

    fn setStatus(self: *const Registers, value: u8) void {
        switch (self.*) {
            .mmio => |m| m.write(.status, value),
            .pci => |*p| p.setStatus(value),
        }
    }

    /// Reset on probe failure before any queues have been activated.
    pub fn abandon(self: *const Registers) void {
        self.setStatus(0);
        if (self.* == .pci) self.pci.abandon();
    }

    fn features(self: *const Registers, page: u32) u32 {
        return switch (self.*) {
            .mmio => |m| blk: {
                m.write(.features_sel, page);
                break :blk m.read(.features);
            },
            .pci => |*p| p.features(page),
        };
    }

    fn accept(self: *const Registers, page: u32, value: u32) void {
        switch (self.*) {
            .mmio => |m| {
                m.write(.driver_features_sel, page);
                m.write(.driver_features, value);
            },
            .pci => |*p| p.accept(page, value),
        }
    }

    /// Accept mandatory features and return only supported optional bits.
    pub fn negotiate(self: *const Registers, required: u32, optional: u32) !u32 {
        self.setStatus(0);
        const start_us = time.uptimeUs();
        while (self.status() != 0) {
            if (time.uptimeUs() -| start_us > 100_000) return error.ResetTimeout;
            Cpu.pause();
        }
        self.setStatus(1);
        self.setStatus(3);
        const offered = self.features(0);
        if (offered & required != required) return error.Unsupported;
        const accepted = required | (offered & optional);
        self.accept(0, accepted);
        if (self.modern()) {
            if (self.features(1) & 1 == 0) return error.Unsupported;
            self.accept(1, 1); // VIRTIO_F_VERSION_1
            self.setStatus(11);
            if (self.status() & 8 == 0) return error.Unsupported;
        } else self.mmio.write(.page_size, addr.page_size);
        return accepted;
    }

    /// Snapshot generation used to detect a torn multi-register config read.
    pub fn generation(self: *const Registers) u32 {
        return switch (self.*) {
            .mmio => |m| if (m.modern) m.read(.config_generation) else 0,
            .pci => |*p| p.common.read(u8, 21),
        };
    }

    /// Read a field in the driver's validated device-specific config window.
    pub fn readConfig(self: *const Registers, comptime T: type, offset: u64) T {
        return switch (self.*) {
            .mmio => |m| blk: {
                const ptr: *const volatile T = m.base.add(0x100 + offset).toPtr(T);
                const value = ptr.*;
                Cpu.ioBarrier();
                break :blk value;
            },
            .pci => |*p| p.device.?.read(T, offset),
        };
    }

    /// Validate each queue before handing DMA pages to the device.
    pub fn checkQueue(self: *Registers, index: u16) !void {
        switch (self.*) {
            .pci => |*p| try p.checkQueue(index, queue_size),
            .mmio => |m| {
                m.write(.queue_sel, index);
                if (m.read(if (m.modern) .queue_ready else .queue_pfn) != 0 or m.read(.queue_max) < queue_size)
                    return error.QueueUnavailable;
            },
        }
    }

    /// Publish a prepared split queue. Pages stay pinned for the device lifetime.
    pub fn attach(self: *const Registers, index: u16, comptime Layout: type, phys: addr.PhysAddr) void {
        const avail = phys.add(@offsetOf(Layout, "avail_flags"));
        const used = phys.add(@offsetOf(Layout, "used_flags"));
        Cpu.ioBarrier();
        switch (self.*) {
            .pci => |*p| p.attach(index, queue_size, phys, avail, used),
            .mmio => |m| {
                m.write(.queue_sel, index);
                m.write(.queue_size, queue_size);
                if (m.modern) {
                    m.setAddress(.desc_low, .desc_high, phys);
                    m.setAddress(.avail_low, .avail_high, avail);
                    m.setAddress(.used_low, .used_high, used);
                    m.write(.queue_ready, 1);
                } else {
                    m.write(.queue_align, addr.page_size);
                    m.write(.queue_pfn, @intCast(phys.toPfn()));
                }
            },
        }
    }

    /// A PCI device can use an independent message even without an INTx pin.
    /// Call after all fallible DMA allocation and before attaching queues.
    pub fn selectInterrupt(self: *Registers, wire: ?u32) !u32 {
        if (wire) |id| if (id == 0 or id >= 1024) return error.NoInterrupt;
        return switch (self.*) {
            .mmio => wire orelse error.NoInterrupt,
            .pci => |*p| try p.selectInterrupt(wire),
        };
    }

    /// Start transfers once all queue state is visible.
    pub fn ready(self: *const Registers) void {
        if (self.* == .pci) self.pci.enable();
        self.setStatus(if (self.modern()) 15 else 7);
    }

    /// Kick the selected queue using its transport-specific notification width.
    pub fn notify(self: *const Registers, index: u16) void {
        switch (self.*) {
            .mmio => |m| m.write(.notify, index),
            .pci => |*p| p.doorbells[index].write(u16, 0, index),
        }
    }

    /// Only INTx needs the PCI ISR read. MSI-X has no level to clear.
    pub fn acknowledge(self: *const Registers) void {
        switch (self.*) {
            .mmio => |m| {
                const pending = m.read(.interrupt_status);
                if (pending != 0) m.write(.interrupt_ack, pending);
            },
            .pci => |*p| if (p.mode != .msix) {
                _ = p.isr.read(u8, 0);
            },
        }
    }
};

/// All drivers use small, fixed, power-of-two queues.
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
