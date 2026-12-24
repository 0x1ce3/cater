//! Layer 3 immutable controller resources discovered before IRQ activation.
//! Per-CPU entries are indexed by logical CPU and published by the BSP.

const std = @import("std");
const fdt = @import("../bus/fdt.zig");
const percpu = @import("../../core/percpu.zig");
const layout = @import("../bus/irq_layout.zig");
const Kind = @import("cater_abi").native.IrqKind;

/// Validated controller resources, indexed by Cater CPU number.
pub const Probe = struct {
    kind: Kind,
    domain: layout.Routing,
    reg: fdt.RegRange,
    contexts: [percpu.max_cpus]u16 = @splat(0),
    files: ?layout.Files = null,
    redistributor: ?fdt.RegRange = null,
    timer: ?u32 = null,
    translation: ?@import("its.zig").Resource = null,
    lpi_limit: u16 = 0,
    lapic: ?@import("../../memory/addr.zig").PhysAddr = null,
    edge: std.bit_set.Static(1024) = .empty,

    /// Highest identity actually supported by the active message controller.
    pub fn messageLimit(self: *const Probe) u16 {
        if (self.lapic != null) return @import("ioapic.zig").last_message;
        return if (self.files) |files| files.identities else self.lpi_limit;
    }
};
