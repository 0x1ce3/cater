//! Architecture-neutral CPU, context, and SMP HAL definitions.
//!
//! Declares shared data contracts used by `kernel/hal/hal.zig` to verify every
//! target architecture implementation at compile time.

const boot_info = @import("../boot/boot_info.zig");

/// Descriptor passed to newly awakened secondary CPUs during SMP bring-up.
pub const SecondaryBootContext = struct {
    /// Logical Cater CPU index (`1..N-1`).
    cpu_id: u32,
    /// Hardware architecture ID (e.g. RISC-V hartid).
    arch_id: u64,
    /// Top of the dedicated kernel boot stack for this CPU.
    stack_top: usize,
    /// Address of the allocated `PerCpu` control block to bind into the Per-CPU register.
    per_cpu_ptr: usize,
    /// Physical address of Cater's active kernel root page table.
    kernel_pt_root_phys: @import("../lib/addr.zig").PhysAddr,
    /// Active paging depth (`3` = Sv39, `4` = Sv48).
    paging_levels: u8,
    /// Architecture-independent kernel entry point invoked once arch state is initialized.
    entry_fn: *const fn (cpu_id: u32) noreturn,
};

/// Unwind information read from one compiler frame with the CPU's ABI.
pub const Caller = extern struct {
    frame: usize,
    return_address: usize,
};

/// Alias for `BootCpuDescriptor` used by SMP bring-up interfaces.
pub const CpuDescriptor = boot_info.BootCpuDescriptor;
