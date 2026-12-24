//! Cater Native ABI interrupt and PCI diagnostics. Consumers read
//! fixed-size snapshots and never dereference device state.

const std = @import("std");

/// Boot controller delivering an enabled external interrupt.
pub const IrqKind = enum(u8) {
    plic,
    aplic,
    imsic,
    gicv3,
    ioapic,

    /// Controller name shared by procfs and diagnostics.
    pub fn name(self: IrqKind) []const u8 {
        return switch (self) {
            .plic => "PLIC",
            .aplic => "APLIC",
            .imsic => "APLIC-IMSIC",
            .gicv3 => "GICv3",
            .ioapic => "IOAPIC",
        };
    }
};

/// Maximum number of external sources at boot.
pub const irq_capacity = 2 + @import("../net_link.zig").capacity;

/// Validate a diagnostic selector before looking up the active source.
/// The active route can cover a smaller range than the architecture.
pub fn validIrqSelector(id: u32) bool {
    if (id == 0) return false;
    return switch (@import("guest").arch) {
        .riscv64 => id <= 2047,
        .x86_64 => id < 24 or (id >= 32 and id < 38),
        .aarch64 => id <= 2047 or (id >= 8192 and id <= std.math.maxInt(u16)),
    };
}

/// One active interrupt route. The delivery count is per hardware claim,
/// including shared lines. The physical register addresses stay private.
pub const IrqInfo = extern struct {
    deliveries: u64,
    hart: u64,
    cpu: u32,
    source: u32,
    context: u16,
    wired_limit: u16,
    message_limit: u16,
    kind: IrqKind,
    owners: u8,

    /// The serial input handler is attached.
    pub const serial: u8 = 1;
    /// The entropy queue is attached.
    pub const entropy: u8 = 2;
    /// First network interface. Higher bits identify later adapters.
    pub const ethernet: u8 = 4;

    /// A dedicated device message bypasses all wired gateways.
    pub fn isMessage(self: IrqInfo) bool {
        if (self.source > self.message_limit) return false;
        return switch (self.kind) {
            .imsic => self.source > self.wired_limit,
            .ioapic => self.source >= 32,
            .gicv3 => self.source >= 8192,
            .plic, .aplic => false,
        };
    }

    /// Number of adapters checked when the controller claims this line.
    pub fn networkCount(self: IrqInfo) u8 {
        return @popCount(self.owners / ethernet);
    }

    /// Number of independent devices attached to the interrupt.
    pub fn clients(self: IrqInfo) u8 {
        return @popCount(self.owners);
    }

    /// Emit the same device names for procfs and interrupt diagnostics.
    pub fn writeClients(self: IrqInfo, writer: *std.Io.Writer) !void {
        const names = [_][]const u8{ "uart", "virtio-rng", "eth0", "eth1", "eth2", "eth3" };
        comptime std.debug.assert(names.len == irq_capacity);
        var first = true;
        for (names, 0..) |label, i| {
            if (self.owners & (@as(u8, 1) << @intCast(i)) == 0) continue;
            if (!first) try writer.writeByte(',');
            try writer.writeAll(label);
            first = false;
        }
    }
};

/// Firmware-discovered PCI function. IRQ zero means no routed INTx line.
/// No physical address or configuration-space access crosses the ABI.
pub const PciInfo = extern struct {
    vendor: u16,
    device: u16,
    bus: u8,
    slot: u8,
    function: u8,
    class_code: u8,
    subclass: u8,
    prog_if: u8,
    revision: u8,
    header_type: u8,
    irq: u32,
};

/// Transport selected by the driver at boot. The legacy PciInfo IRQ
/// remains the physical INTx route even when MSI-X is in use.
pub const PciInterrupt = extern struct {
    source: u32 = 0,
    vectors: u16 = 0,
    vector: u16 = unmapped,
    queue: u16 = unmapped,
    mode: Mode = .unbound,
    fallback: Fallback = .none,

    /// No queue or table slot is bound.
    pub const unmapped = 0xffff;
    /// Effective interrupt path of a function claimed by Cater.
    pub const Mode = enum(u8) { unbound, polling, intx, msix };
    /// Reason for routing a VirtIO interrupt over the wired pin.
    pub const Fallback = enum(u8) {
        none,
        absent,
        unavailable,
        invalid,
        rejected,

        /// Stable diagnostic text shared by inventory readers.
        pub fn name(self: Fallback) []const u8 {
            return switch (self) {
                .none => "none",
                .absent => "no MSI-X capability",
                .unavailable => "no IMSIC target",
                .invalid => "unusable MSI-X table",
                .rejected => "MSI-X setup refused",
            };
        }
    };
};

/// Per-function memory resource summary. No physical or bus addresses
/// escape the kernel. A paired BAR has a length in its low slot only.
pub const PciResources = extern struct {
    bars: [6]u64 = @splat(0),
    memory_window: u64 = 0,
    prefetch_window: u64 = 0,
    rom: u64 = 0,
    assigned: u8 = 0,
    wide: u8 = 0,
    prefetch: u8 = 0,
    pending: u8 = 0,
    secondary: u8 = 0,
    subordinate: u8 = 0,
    flags: u8 = 0,
    _reserved: u8 = 0,

    /// A complete measurement and validation succeeded.
    pub const valid: u8 = 1;
    /// The conventional memory forwarding aperture changed.
    pub const memory_changed: u8 = 2;
    /// The prefetchable forwarding aperture changed.
    pub const prefetch_changed: u8 = 4;
    /// The prefetchable aperture supports upper address registers.
    pub const prefetch_wide: u8 = 8;
    /// The kernel numbered this bridge during enumeration.
    pub const bus_assigned: u8 = 16;
};
