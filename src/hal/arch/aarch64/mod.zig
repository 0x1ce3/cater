//! Layer 0 AArch64 EL1 CPU contract. Each CPU owns its system registers.
//! The BSP publishes immutable boot parameters before releasing secondary CPUs.

const std = @import("std");
const cpu = @import("../../cpu.zig");

/// ELF EM_AARCH64.
pub const elf_machine: u16 = 183;
/// Isolated EL0 kernel tests.
pub const TestImages = @import("test_images.zig");
/// EL1 exception vectors and EL0 register access.
pub const Trap = @import("trap.zig");
/// Translation descriptors, root selection and TLBI operations.
pub const Mmu = @import("mmu.zig");
/// CPU interface to an FDT-discovered GICv3 distributor.
pub const Gic = @import("gic.zig");

/// Local execution control. DAIF.I is the IRQ mask used by spin locks.
pub const Cpu = struct {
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
};

/// Kernel CPU pointer independent of the EL0 TLS register.
pub const PerCpu = struct {
    /// Read the local CPU binding.
    pub inline fn getPointer() usize {
        return asm volatile ("mrs %[ptr], tpidr_el1"
            : [ptr] "=r" (-> usize),
        );
    }

    /// Bind this CPU before any scheduling or logging.
    pub inline fn setPointer(ptr: usize) void {
        asm volatile ("msr tpidr_el1, %[ptr]"
            :
            : [ptr] "r" (ptr),
            : .{ .memory = true });
    }
};

extern fn armSwitchContext(prev: *usize, next: usize) callconv(.c) void;
extern fn armThreadTrampoline() callconv(.c) noreturn;

/// Callee-saved kernel register frames.
pub const Context = struct {
    /// AAPCS64 records store the caller FP and LR at the current FP.
    pub fn caller(fp: usize) cpu.Caller {
        const record: *const cpu.Caller = @ptrFromInt(fp);
        return record.*;
    }

    /// Build a suspended x19..x30 frame with a zero frame pointer.
    pub fn initKernelStack(top: usize, entry: *const fn (usize) void, arg: usize) usize {
        const sp = std.mem.alignBackward(usize, top, 16) - 96;
        const regs: *[12]usize = @ptrFromInt(sp);
        regs.* = @splat(0);
        regs[0] = @intFromPtr(entry);
        regs[1] = arg;
        regs[11] = @intFromPtr(&armThreadTrampoline);
        return sp;
    }

    /// The scheduler holds the destination run queue locked across this switch.
    pub inline fn switchContext(prev: *usize, next: usize) void {
        armSwitchContext(prev, next);
    }
};

/// Architected virtual counter and per-CPU timer.
pub const Time = struct {
    /// Read the platform counter frequency at boot.
    pub fn frequency() u64 {
        return asm volatile ("mrs %[v], cntfrq_el0"
            : [v] "=r" (-> u64),
        );
    }

    /// Sample the virtual count after preceding instructions.
    pub inline fn readCounter() u64 {
        return asm volatile ("isb\n mrs %[v], cntvct_el0"
            : [v] "=r" (-> u64),
        );
    }

    /// Rearm the virtual timer at an absolute counter value.
    pub fn setNextEvent(deadline: u64) void {
        asm volatile ("msr cntv_cval_el0, %[v]\n msr cntv_ctl_el0, %[on]\n isb"
            :
            : [v] "r" (deadline),
              [on] "r" (@as(u64, 1)),
            : .{ .memory = true });
    }
};

extern fn armStartCpu(ctx: *const cpu.SecondaryBootContext, stack: usize) callconv(.c) noreturn;

/// CPU startup and scheduler wakeups.
pub const Smp = struct {
    /// Signal exactly the requested MPIDR affinity.
    pub const sendIpi = Gic.sendIpi;

    /// Each launch context is immutable until the AP reports online.
    pub fn startSecondaryCpu(desc: cpu.CpuDescriptor, ctx: *const cpu.SecondaryBootContext) bool {
        if (desc.is_bsp or desc.arch_id != ctx.arch_id) return false;
        return @import("../../../boot/limine.zig").wakeSecondaryCpu(desc, secondary, @intFromPtr(ctx));
    }

    fn secondary(arg: usize) callconv(.c) noreturn {
        const ctx: *const cpu.SecondaryBootContext = @ptrFromInt(arg);
        Cpu.disableIrq();
        PerCpu.setPointer(ctx.per_cpu_ptr);
        Trap.init();
        const root = Mmu.PageTableRoot{ .root_phys = ctx.kernel_pt_root_phys, .levels = ctx.paging_levels };
        root.activate();
        armStartCpu(ctx, ctx.stack_top);
    }
};

/// Dispatch using the kernel calling convention on the new idle stack.
export fn armSecondaryMain(ctx: *const cpu.SecondaryBootContext) callconv(.c) noreturn {
    ctx.entry_fn(ctx.cpu_id);
}

/// EL1 has no firmware console service. Retain boot diagnostics until the
/// BSP installs the discovered UART, before enabling interrupts or APs.
pub const Console = struct {
    var bytes: [8192]u8 = undefined;
    var used: usize = 0;

    /// Capture bounded output while the BSP is the sole writer.
    pub fn writeByte(byte: u8) void {
        if (used < bytes.len) {
            bytes[used] = byte;
            used += 1;
        }
    }

    /// Hand the early boot stream to the permanent console once.
    pub fn drain(put: *const fn (u8) void) void {
        for (bytes[0..used]) |byte| put(byte);
        used = 0;
    }
};

/// PSCI power management on the QEMU virt hypervisor conduit.
pub const Power = struct {
    /// Issue SYSTEM_OFF. The serial test report carries pass or fail status.
    pub fn shutdown(_: bool) noreturn {
        Cpu.disableIrq();
        asm volatile ("hvc #0"
            :
            : [id] "{x0}" (@as(u64, 0x84000008)),
            : .{ .memory = true });
        while (true) Cpu.halt();
    }
};
