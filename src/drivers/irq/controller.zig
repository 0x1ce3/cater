//! Platform-independent External Interrupt Controller VTable interface.
//!
//! Abstracts RISC-V PLIC/APLIC, ARM GICv3, and x86 IOAPIC behind one uniform
//! runtime contract consumed by drivers and Layer 1 external IRQ dispatch.

/// Runtime VTable contract implemented by external interrupt controllers.
pub const IrqController = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        enableIrq: *const fn (ctx: *anyopaque, hart_id: u32, irq_id: u32, priority: u32) void,
        disableIrq: *const fn (ctx: *anyopaque, hart_id: u32, irq_id: u32) void,
        claim: *const fn (ctx: *anyopaque, hart_id: u32) ?u32,
        complete: *const fn (ctx: *anyopaque, hart_id: u32, irq_id: u32) void,
    };

    /// Enables external interrupt `irq_id` for `hart_id` with non-zero `priority`.
    pub inline fn enableIrq(self: IrqController, hart_id: u32, irq_id: u32, priority: u32) void {
        self.vtable.enableIrq(self.ctx, hart_id, irq_id, priority);
    }

    /// Masks external interrupt `irq_id` for `hart_id`.
    pub inline fn disableIrq(self: IrqController, hart_id: u32, irq_id: u32) void {
        self.vtable.disableIrq(self.ctx, hart_id, irq_id);
    }

    /// Claims the highest-priority pending external interrupt for `hart_id`, or `null` if spurious.
    pub inline fn claim(self: IrqController, hart_id: u32) ?u32 {
        return self.vtable.claim(self.ctx, hart_id);
    }

    /// Signals End-of-Interrupt completion for `irq_id` on `hart_id`.
    pub inline fn complete(self: IrqController, hart_id: u32, irq_id: u32) void {
        self.vtable.complete(self.ctx, hart_id, irq_id);
    }
};
