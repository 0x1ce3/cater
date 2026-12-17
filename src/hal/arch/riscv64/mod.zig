//! RISC-V 64 architecture module implementing Cater's compile-time HAL contract.
//!
//! Exports `Cpu`, `PerCpu`, `Trap`, `Mmu`, `Context`, `Smp`, `Time`, `Console`,
//! and `Power` verified statically by `src/hal/hal.zig`.

const csr = @import("csr.zig");
const sbi = @import("sbi.zig");
const trap = @import("trap.zig");
const cpu_types = @import("../../cpu.zig");
const limine = @import("../../../boot/limine.zig");

/// RISC-V 64 CPU control, interrupt masking, and memory barrier primitives.
pub const Cpu = struct {
    /// Halts the current hart until the next enabled interrupt arrives.
    pub inline fn halt() void {
        asm volatile ("wfi");
    }

    /// Low-power spin-wait hint for busy loops.
    pub inline fn pause() void {
        asm volatile ("" ::: .{ .memory = true });
    }

    /// Returns true if S-mode global interrupts (`sstatus.SIE`) are enabled.
    pub inline fn irqEnabled() bool {
        return (csr.readSstatus() & csr.Sstatus.sie) != 0;
    }

    /// Enables S-mode global interrupts (`sstatus.SIE`).
    pub inline fn enableIrq() void {
        csr.setSstatus(csr.Sstatus.sie);
    }

    /// Disables S-mode global interrupts (`sstatus.SIE`).
    pub inline fn disableIrq() void {
        _ = csr.clearSstatus(csr.Sstatus.sie);
    }

    /// Atomically disables S-mode interrupts and returns the prior `sstatus` value.
    pub inline fn saveAndDisableIrq() usize {
        return csr.clearSstatus(csr.Sstatus.sie);
    }

    /// Restores the `sstatus.SIE` bit from a value previously returned by `saveAndDisableIrq`.
    pub inline fn restoreIrq(saved_state: usize) void {
        if ((saved_state & csr.Sstatus.sie) != 0) {
            csr.setSstatus(csr.Sstatus.sie);
        }
    }

    /// Full read/write hardware memory fence.
    pub inline fn memoryBarrier() void {
        asm volatile ("fence rw, rw" ::: .{ .memory = true });
    }

    /// Enables Supervisor timer, software (IPI), and external (PLIC) interrupt sources in `sie`.
    pub fn enableCoreInterruptSources() void {
        csr.setSie(csr.Sie.ssie | csr.Sie.stie | csr.Sie.seie);
    }
};

/// Per-CPU pointer binding using RISC-V's dedicated `tp` (`x4`) register.
pub const PerCpu = struct {
    /// Returns the raw address stored in `tp` (`0` before Per-CPU init).
    pub inline fn getPointer() usize {
        return csr.readTp();
    }

    /// Stores the current CPU's `PerCpu` control block pointer into `tp`.
    pub inline fn setPointer(ptr: usize) void {
        csr.writeTp(ptr);
    }
};

/// Trap vector management and dispatch hook binding.
pub const Trap = struct {
    pub const TrapFrame = trap.TrapFrame;
    pub const init = trap.init;
    pub const setHooks = trap.setHooks;
};

/// Placeholder MMU namespace (populated with Sv39/Sv48 implementation in Milestone 4).
pub const Mmu = struct {
    /// Returns the current hardware page table register (`satp`).
    pub inline fn currentSatp() u64 {
        return csr.readSatp();
    }

    /// Flushes all entries in the local TLB.
    pub inline fn flushLocalAll() void {
        csr.sfenceVmaAll();
    }
};

/// Placeholder Context namespace (populated with `context.S` switch in Milestone 5).
pub const Context = struct {
    pub const CpuContext = extern struct {
        ra: u64 = 0,
        sp: u64 = 0,
        s: [12]u64 = @splat(0),
    };
};

/// Symmetric multiprocessing primitives backed by SBI `sPI` and Limine MP handoff.
pub const Smp = struct {
    /// Sends a Supervisor Software Interrupt (IPI) to the specified target hardware hart ID.
    pub fn sendIpi(target_arch_id: u64) void {
        _ = sbi.sendIpi(1, @intCast(target_arch_id));
    }

    /// Placeholder secondary CPU wake hook (completed in Milestone 5).
    pub fn startSecondaryCpu(
        desc: cpu_types.CpuDescriptor,
        ctx: *const cpu_types.SecondaryBootContext,
    ) bool {
        _ = desc;
        _ = ctx;
        _ = limine;
        return false;
    }
};

/// Monotonic time counter (`rdtime`) and SBI timer scheduling.
pub const Time = struct {
    /// Reads the raw hardware monotonic counter ticks.
    pub inline fn readCounter() u64 {
        return csr.readTime();
    }

    /// Programs the next per-hart timer interrupt at absolute counter value `deadline`.
    pub fn setNextEvent(deadline: u64) void {
        _ = sbi.setTimer(deadline);
    }
};

/// Early emergency debug console backed by SBI DBCN / legacy putchar.
pub const Console = struct {
    pub const writeByte = sbi.debugConsoleWriteByte;
};

/// Firmware poweroff fallback via SBI SRST.
pub const Power = struct {
    pub fn shutdown(failed: bool) noreturn {
        sbi.systemReset(.shutdown, if (failed) .system_failure else .no_reason);
    }
};
