//! Per-CPU control block and logical CPU topology registry.
//!
//! Each online CPU binds its architectural Per-CPU register (`tp` on riscv64)
//! to a 64-byte cache-line-aligned `PerCpu` entry, eliminating false sharing
//! and enabling O(1) lock-free access to `cpu_id`, `spinlock_depth`, and the
//! active thread pointer.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const boot_info = @import("../boot/boot_info.zig");
const VirtAddr = @import("../lib/addr.zig").VirtAddr;

/// Maximum logical CPUs supported in static Per-CPU storage.
pub const max_cpus: usize = 64;

/// Cache-line-aligned per-CPU kernel state bound to the hardware Per-CPU register.
pub const PerCpu = struct {
    /// Logical zero-based Cater CPU index (`0` = BSP).
    cpu_id: u32 = 0,
    /// Padding to keep 8-byte alignment for hardware IDs.
    _pad0: u32 = 0,
    /// Architectural hardware CPU identifier (RISC-V hartid, x86 LAPIC ID, ARM MPIDR).
    arch_id: u64 = 0,
    /// Nesting depth of currently held `IrqSpinLock`s on this CPU.
    spinlock_depth: u32 = 0,
    /// Nesting depth of preemption-disabled regions on this CPU.
    preempt_disable_depth: u32 = 0,
    /// True once this CPU has completed early arch init and entered the scheduler.
    online: std.atomic.Value(bool) = .init(false),
    /// Set by timer ticks or cross-CPU wakeups when preemption is requested on trap exit.
    need_resched: std.atomic.Value(bool) = .init(false),
    /// Set once before enabling interrupts. Only hard IRQ work uses it.
    irq_stack_base: VirtAddr = .fromInt(0),
    /// Per-CPU monotonic timer tick counter.
    ticks: std.atomic.Value(u64) = .init(0),
    /// Per-CPU count of received Inter-Processor Interrupts.
    ipi_count: std.atomic.Value(u64) = .init(0),
    /// Number of external interrupt entries, including shared IRQ lines.
    external_count: std.atomic.Value(u64) = .init(0),
    /// Opaque pointer to the currently executing `*Thread` (typed in `ke/sched/scheduler.zig`).
    current_thread: ?*anyopaque = null,
    /// Opaque pointer to this CPU's dedicated `*Thread` idle task.
    idle_thread: ?*anyopaque = null,
};

var cpu_table: [max_cpus]PerCpu align(64) = @splat(.{});
var discovered_cpu_count: u32 = 1;
var online_cpu_count: std.atomic.Value(u32) = .init(0);

/// Initializes the Per-CPU table from `BootInfo.cpu_descriptors` and binds CPU 0 (BSP).
pub fn initBsp(info: *const boot_info.BootInfo) void {
    const count: usize = @min(info.cpu_descriptors.len, max_cpus);
    discovered_cpu_count = @intCast(@max(count, 1));

    for (0..discovered_cpu_count) |i| {
        cpu_table[i] = .{
            .cpu_id = @intCast(i),
            .arch_id = if (i < info.cpu_descriptors.len) info.cpu_descriptors[i].arch_id else info.arch_bsp_id,
        };
    }

    bindCurrentCpu(0);
    markCurrentOnline();
}

/// Binds the calling CPU's architectural Per-CPU register to `&cpu_table[cpu_id]`.
pub fn bindCurrentCpu(cpu_id: u32) void {
    std.debug.assert(cpu_id < discovered_cpu_count);
    hal.PerCpu.setPointer(@intFromPtr(&cpu_table[cpu_id]));
}

/// Marks the calling CPU online and increments the global online counter.
pub fn markCurrentOnline() void {
    const c = current();
    if (!c.online.swap(true, .acq_rel)) {
        _ = online_cpu_count.fetchAdd(1, .acq_rel);
    }
}

/// Returns a pointer to the calling CPU's `PerCpu` block (falls back to CPU 0 before init).
pub inline fn current() *PerCpu {
    const raw = hal.PerCpu.getPointer();
    if (raw == 0) return &cpu_table[0];
    return @ptrFromInt(raw);
}

/// Returns the logical zero-based CPU index of the calling CPU.
pub fn currentCpuId() u32 {
    return current().cpu_id;
}

/// Returns a pointer to the `PerCpu` control block for `cpu_id`.
pub fn byId(cpu_id: u32) *PerCpu {
    std.debug.assert(cpu_id < discovered_cpu_count);
    return &cpu_table[cpu_id];
}

/// Returns total logical CPUs discovered at boot.
pub fn totalCount() u32 {
    return discovered_cpu_count;
}

/// Returns number of CPUs currently marked online.
pub fn onlineCount() u32 {
    return online_cpu_count.load(.acquire);
}
