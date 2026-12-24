//! Layer 3 external interrupt controller selection and per-line accounting.
//! The BSP publishes the initialized fabric once. One target CPU owns all
//! changes to a route and masks local interrupts while registering users.
//! Readers observe complete records and atomic hardware claim counters.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const percpu = @import("../../core/percpu.zig");
const addr = @import("../../memory/addr.zig");
const kernel = @import("../../memory/kernel_space.zig");
const native = @import("cater_abi").native;
const contract = @import("controller.zig");
const layout = @import("../bus/irq_layout.zig");
const IrqController = contract.IrqController;
const ioapic = @import("ioapic.zig");
const Plic = @import("plic.zig").Plic(Registers);
const Aplic = @import("aplic.zig").Aplic(Registers, hal.InterruptFile);

/// The BSP resolves all device tree resources before enabling sources.
pub const Probe = @import("probe.zig").Probe;

const Registers = struct {
    base: addr.VirtAddr,

    /// The probe has already bounded all context and source offsets.
    pub fn read(self: Registers, offset: usize) u32 {
        const ptr: *const volatile u32 = self.base.add(offset).toPtr(u32);
        const value = ptr.*;
        hal.Cpu.ioBarrier();
        return value;
    }

    /// Read a register containing an entire queue position or table pointer.
    pub fn read64(self: Registers, offset: usize) u64 {
        const ptr: *const volatile u64 = self.base.add(offset).toPtr(u64);
        const value = ptr.*;
        hal.Cpu.ioBarrier();
        return value;
    }

    /// The distributor requires a single aligned affinity write.
    pub fn write64(self: Registers, offset: usize, value: u64) void {
        const ptr: *volatile u64 = self.base.add(offset).toPtr(u64);
        hal.Cpu.ioBarrier();
        ptr.* = value;
        hal.Cpu.ioBarrier();
    }

    /// Order the device acknowledgment before a completion or resample.
    pub fn write(self: Registers, offset: usize, value: u32) void {
        const ptr: *volatile u32 = self.base.add(offset).toPtr(u32);
        hal.Cpu.ioBarrier();
        ptr.* = value;
        hal.Cpu.ioBarrier();
    }
};

const Line = struct {
    source: u32,
    owners: std.atomic.Value(u8),
    count: std.atomic.Value(u64) = .init(0),
    masked: bool = false,
};

const Hardware = if (hal.Gic != void) union(enum) {
    gic: @import("gicv3.zig").Gic(Registers, hal.Gic),
} else if (hal.LocalApic != void) union(enum) {
    ioapic: ioapic.IoApic(Registers, hal.LocalApic),
} else union(enum) {
    plic: Plic,
    aplic: Aplic,
};

const Fabric = struct {
    probe: Probe,
    hardware: Hardware,
    target: u32,
    lines: [native.irq_capacity]Line = undefined,
    count: std.atomic.Value(usize) = .init(0),

    fn initializeLocal(self: *const Fabric) void {
        const index = self.probe.contexts[percpu.currentCpuId()];
        switch (self.hardware) {
            inline else => |hw| hw.initHart(index),
        }
    }

    fn line(self: *Fabric, id: u32) ?*Line {
        for (self.lines[0..self.count.load(.acquire)]) |*entry| {
            if (entry.source == id) return entry;
        }
        return null;
    }

    fn localIndex(self: *const Fabric, hart: u32) u16 {
        const cpu = percpu.current();
        std.debug.assert(cpu.arch_id == hart);
        return self.probe.contexts[cpu.cpu_id];
    }

    fn enable(ctx: *anyopaque, hart: u32, id: u32, priority: u32, client: contract.Client) void {
        const self: *Fabric = @ptrCast(@alignCast(ctx));
        const saved = hal.Cpu.saveAndDisableIrq();
        defer hal.Cpu.restoreIrq(saved);
        const index = self.localIndex(hart);
        std.debug.assert(self.target == percpu.currentCpuId());
        const first_message: u32 = if (hal.Gic != void) @import("its.zig").first else if (hal.LocalApic != void) ioapic.first_message else self.probe.domain.sources + 1;
        const route_valid = id <= self.probe.domain.sources or (id >= first_message and id <= self.probe.messageLimit());
        std.debug.assert(id != 0 and route_valid and priority > 0 and priority < 8);
        const owner: u8 = switch (client) {
            .serial => native.IrqInfo.serial,
            .entropy => native.IrqInfo.entropy,
            .ethernet => |slot| native.IrqInfo.ethernet << slot,
        };
        if (self.line(id)) |existing| {
            // Reprogramming a live line could lose an interrupt while a
            // second driver is starting.
            _ = existing.owners.fetchOr(owner, .release);
            if (!existing.masked) return;
            existing.masked = false;
        } else {
            const next = self.count.load(.monotonic);
            self.lines[next] = .{ .source = id, .owners = .init(owner) };
            self.count.store(next + 1, .release);
        }
        switch (self.hardware) {
            inline else => |*hw| hw.enable(index, id, priority),
        }
    }

    fn disable(ctx: *anyopaque, hart: u32, id: u32) void {
        const self: *Fabric = @ptrCast(@alignCast(ctx));
        const saved = hal.Cpu.saveAndDisableIrq();
        defer hal.Cpu.restoreIrq(saved);
        if (percpu.currentCpuId() != self.target) return;
        const route = self.line(id) orelse return;
        route.masked = true;
        const index = self.localIndex(hart);
        switch (self.hardware) {
            inline else => |*hw| hw.disable(index, id),
        }
    }

    fn claim(ctx: *anyopaque, hart: u32) ?u32 {
        const self: *Fabric = @ptrCast(@alignCast(ctx));
        const index = self.localIndex(hart);
        const source = switch (self.hardware) {
            inline else => |hw| hw.claim(index),
        } orelse return null;
        if (self.line(source)) |entry| _ = entry.count.fetchAdd(1, .monotonic);
        return source;
    }

    fn complete(ctx: *anyopaque, hart: u32, id: u32) void {
        const self: *Fabric = @ptrCast(@alignCast(ctx));
        const index = self.localIndex(hart);
        switch (self.hardware) {
            inline else => |hw| hw.complete(index, id),
        }
    }

    const vtable = IrqController.VTable{
        .enableIrq = enable,
        .disableIrq = disable,
        .claim = claim,
        .complete = complete,
    };
};

var active = std.atomic.Value(?*Fabric).init(null);

/// Map exactly the selected supervisor domain and set up the boot CPU.
pub fn activate(probe: Probe, allocator: std.mem.Allocator) !*const Probe {
    const state = try allocator.create(Fabric);
    errdefer allocator.destroy(state);
    const registers: Registers = .{ .base = try kernel.mapMmio(probe.reg.phys_base, probe.reg.size) };
    var resolved = probe;
    const sources = probe.domain.sources;
    const hardware: Hardware = if (hal.Gic != void) blk: {
        if (probe.kind != .gicv3) return error.UnsupportedController;
        break :blk .{ .gic = try @import("gicv3.zig").Gic(Registers, hal.Gic).init(registers, &resolved) };
    } else if (hal.LocalApic != void) blk: {
        if (probe.kind != .ioapic or probe.lapic == null) return error.UnsupportedController;
        const chip = try ioapic.IoApic(Registers, hal.LocalApic).init(registers);
        resolved.domain.sources = @intCast(chip.last);
        break :blk .{ .ioapic = chip };
    } else switch (probe.kind) {
        .gicv3, .ioapic => return error.UnsupportedController,
        .plic => .{ .plic = .{ .regs = registers, .sources = sources } },
        .aplic, .imsic => .{ .aplic = .{
            .regs = registers,
            .sources = sources,
            .identities = if (probe.files) |files| files.identities else 0,
        } },
    };
    state.* = .{ .probe = resolved, .target = percpu.currentCpuId(), .hardware = hardware };
    if (hal.InterruptFile != void and state.hardware == .aplic) try state.hardware.aplic.init();
    state.initializeLocal();
    if (hal.Gic != void) {
        state.hardware.gic.initMessages(&state.probe) catch |err| {
            @import("../../core/diagnostics/log.zig").warn(.irq, "Cannot activate ITS ({s}), retaining INTx", .{@errorName(err)});
        };
    }
    active.store(state, .release);
    return &state.probe;
}

/// Initialize the current secondary CPU before unmasking its interrupts.
pub fn initSecondary(hart: u64) void {
    std.debug.assert(percpu.current().arch_id == hart);
    const state = active.load(.acquire) orelse return;
    state.initializeLocal();
}

/// Return the common VTable only after the BSP is ready.
pub fn controller() ?IrqController {
    const state = active.load(.acquire) orelse return null;
    return .{ .ctx = state, .vtable = &Fabric.vtable };
}

/// Identify private sources on platforms with one shared interrupt vector.
pub fn classify(id: u32) hal.trap_types.TrapKind {
    if (hal.Gic != void) {
        if (id == hal.Gic.ipi) return .software_ipi;
        if (active.load(.acquire)) |state| {
            if (state.probe.timer == id) return .timer_irq;
        }
    }
    return .external_irq;
}

/// Only a successfully activated domain can route PCI or MMIO devices.
pub fn routing() layout.Routing {
    const state = active.load(.acquire) orelse return .{};
    return state.probe.domain;
}

/// Build one private identity pool for the BSP's boot-time PCI scan.
pub fn messages(parent: ?u32) layout.Messages {
    const state = active.load(.acquire) orelse return .{};
    std.debug.assert(state.target == percpu.currentCpuId());
    if (hal.Gic != void) {
        if (state.hardware.gic.service) |*service| return service.messages(parent orelse return .{});
        return .{};
    }
    if (hal.LocalApic != void) return ioapic.messages(state.probe.lapic.?, hal.LocalApic.id(), hal.LocalApic.external_base);
    return .init(state.probe.files orelse return .{}, parent orelse return .{}, state.probe.contexts[state.target], state.probe.domain.sources);
}

/// Read a single line without touching the controller or consuming an IRQ.
pub fn info(index: u64) ?native.IrqInfo {
    const state = active.load(.acquire) orelse return null;
    if (index >= state.count.load(.acquire)) return null;
    const entry = &state.lines[@intCast(index)];
    return .{
        .source = entry.source,
        .hart = percpu.byId(state.target).arch_id,
        .cpu = state.target,
        .context = state.probe.contexts[state.target],
        .kind = state.probe.kind,
        .wired_limit = state.probe.domain.sources,
        .message_limit = state.probe.messageLimit(),
        .owners = entry.owners.load(.acquire),
        .deliveries = entry.count.load(.monotonic),
    };
}
