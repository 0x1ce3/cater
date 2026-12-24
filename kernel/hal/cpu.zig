//! Architecture-neutral CPU, context, and SMP HAL definitions.
//!
//! Declares shared data contracts used by `kernel/hal/hal.zig` to verify every
//! target architecture implementation at compile time.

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

/// Architecture-neutral descriptor for a discoverable logical CPU.
pub const CpuDescriptor = struct {
    /// Logical Cater CPU index (`0` is always the bootstrap processor).
    cpu_id: u32,
    /// Hardware architecture CPU ID (RISC-V hartid, x86 LAPIC ID, ARM MPIDR).
    arch_id: u64,
    /// True if this descriptor identifies the bootstrap processor.
    is_bsp: bool,
    /// One-shot launch prepared by the active boot protocol, if supported.
    start: ?*const fn (u32, Entry, usize) bool = null,

    /// Architecture trampoline receiving an immutable launch context.
    pub const Entry = *const fn (usize) callconv(.c) noreturn;

    /// Only the bootstrap CPU may issue this call, once per secondary.
    pub fn wake(self: CpuDescriptor, entry: Entry, argument: usize) bool {
        if (self.is_bsp) return false;
        const launch = self.start orelse return false;
        return launch(self.cpu_id, entry, argument);
    }
};

test "only an available secondary dispatches through the boot adapter" {
    const testing = @import("std").testing;
    const Adapter = struct {
        fn enter(_: usize) callconv(.c) noreturn {
            unreachable;
        }

        fn start(cpu: u32, entry: CpuDescriptor.Entry, arg: usize) bool {
            return cpu == 2 and entry == &enter and arg == 17;
        }
    };
    var cpu: CpuDescriptor = .{ .cpu_id = 2, .arch_id = 42, .is_bsp = false };
    try testing.expect(!cpu.wake(Adapter.enter, 17));
    cpu.start = Adapter.start;
    try testing.expect(cpu.wake(Adapter.enter, 17));
    cpu.is_bsp = true;
    try testing.expect(!cpu.wake(Adapter.enter, 17));
}
