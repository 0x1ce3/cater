//! Layer 0 local EL1 operations. DAIF masks and barriers affect this CPU.
//! Private interrupt sources are enabled after the GIC interface is ready.

const Gic = @import("gic.zig");

/// Sleep pending interrupt delivery.
pub inline fn halt() void {
    asm volatile ("wfi" ::: .{ .memory = true });
}

/// Hint that a polling loop is waiting for another CPU.
pub inline fn pause() void {
    asm volatile ("yield" ::: .{ .memory = true });
}

fn masks() usize {
    return asm volatile ("mrs %[v], daif"
        : [v] "=r" (-> usize),
        :
        : .{ .memory = true });
}

/// Query the local IRQ mask.
pub inline fn irqEnabled() bool {
    return masks() & 128 == 0;
}

/// Unmask IRQs after the local vector and interrupt stack are ready.
pub inline fn enableIrq() void {
    asm volatile ("msr daifclr, #2" ::: .{ .memory = true });
}

/// Mask normal IRQ delivery without disturbing other exception masks.
pub inline fn disableIrq() void {
    asm volatile ("msr daifset, #2" ::: .{ .memory = true });
}

/// Return the previous interrupt state for a nested critical section.
pub fn saveAndDisableIrq() usize {
    const old = masks();
    disableIrq();
    return old;
}

/// Reopen IRQs only at the outermost enabled boundary.
pub fn restoreIrq(old: usize) void {
    if (old & 128 == 0) enableIrq();
}

/// Order shared normal memory.
pub inline fn memoryBarrier() void {
    asm volatile ("dmb ish" ::: .{ .memory = true });
}

/// Order DMA and device register accesses.
pub inline fn ioBarrier() void {
    asm volatile ("dmb sy" ::: .{ .memory = true });
}

/// Synchronize local instruction fetch after publishing code pages.
pub fn syncInstructionCache() void {
    asm volatile ("dsb ish\n ic iallu\n dsb ish\n isb" ::: .{ .memory = true });
}

/// Invalidate instructions on all inner-shareable CPUs.
pub fn syncSharedInstructions() void {
    asm volatile ("dsb ish\n ic ialluis\n dsb ish\n isb" ::: .{ .memory = true });
}

/// The GIC driver configures private sources before the first timer event.
pub fn enableCoreInterruptSources() void {
    Gic.enable();
}
