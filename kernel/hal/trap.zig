//! Architecture-neutral trap classification and dispatch hook contracts.
//!
//! Allows Layer 0 (`hal/arch/<arch>`) to dispatch timer ticks, IPIs, external
//! device IRQs, and synchronous faults upward to Layer 1 (`ke`) and Layer 3
//! (`drivers`) via registered callbacks without direct upward imports.

/// High-level trap cause classification common across 64-bit architectures.
pub const TrapKind = enum {
    timer_irq,
    software_ipi,
    external_irq,
    page_fault_read,
    page_fault_write,
    page_fault_exec,
    syscall,
    illegal_instruction,
    breakpoint,
    other_exception,
};

/// Architecture-independent trap context summary passed to upward hooks.
pub const TrapInfo = struct {
    kind: TrapKind,
    raw_cause: u64,
    fault_addr: u64,
    instruction_ptr: u64,
    from_user: bool,
};

/// Upward callback hooks installed by Layer 1 (`ke`) and Layer 4 (`personalities`) during init.
pub const TrapHooks = struct {
    /// Top of this CPU's guarded interrupt stack. Handlers cannot sleep
    /// or switch threads until control returns to the interrupted stack.
    irq_stack_top: ?*const fn () usize = null,
    /// Report unexpected interrupt codes on the guarded IRQ stack.
    on_unhandled_irq: ?*const fn (code: u64, pc: u64) void = null,
    on_timer_irq: ?*const fn () void = null,
    on_software_ipi: ?*const fn () void = null,
    on_external_irq: ?*const fn () void = null,
    /// Enter the kernel from user execution with local interrupts masked.
    on_user_trap: ?*const fn () void = null,
    on_syscall: ?*const fn (frame_opaque: *anyopaque) void = null,
    on_exception: ?*const fn (info: TrapInfo, frame_opaque: *anyopaque) bool = null,
    /// Invoked right before returning from an interrupt or syscall trap to allow safe preemption.
    on_irq_exit: ?*const fn () void = null,
    /// Run deferred work only on a return to user mode, after preemption.
    on_user_return: ?*const fn (frame_opaque: *anyopaque) void = null,
};
