//! RISC-V 64 architecture module implementing Cater's compile-time HAL contract.
//!
//! Exports `Cpu`, `PerCpu`, `Trap`, `Mmu`, `Context`, `Smp`, `Time`, `Console`,
//! and `Power` verified statically by `kernel/hal/hal.zig`.

/// Instruction images used by the kernel integration tests.
pub const TestImages = @import("test_images.zig");

const csr = @import("csr.zig");
const sbi = @import("sbi.zig");
const trap = @import("trap.zig");
const riscv_mmu = @import("mmu.zig");
const riscv_smp = @import("smp.zig");
const cpu_types = @import("../../cpu.zig");

/// ELF e_machine identifier for RISC-V user programs.
pub const elf_machine: u16 = 243;

/// Local supervisor interrupt file operations for AIA-capable harts.
pub const InterruptFile = @import("imsic.zig");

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
    pub fn saveAndDisableIrq() usize {
        return csr.clearSstatus(csr.Sstatus.sie);
    }

    /// Restores the `sstatus.SIE` bit from a value previously returned by `saveAndDisableIrq`.
    pub fn restoreIrq(saved_state: usize) void {
        if ((saved_state & csr.Sstatus.sie) != 0) {
            csr.setSstatus(csr.Sstatus.sie);
        }
    }

    /// Full read/write hardware memory fence.
    pub inline fn memoryBarrier() void {
        asm volatile ("fence rw, rw" ::: .{ .memory = true });
    }

    /// Orders device register accesses against both memory and other I/O.
    pub inline fn ioBarrier() void {
        asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
    }

    /// Synchronizes the instruction stream with recently written executable pages (`fence.i`).
    pub fn syncInstructionCache() void {
        asm volatile ("fence.i" ::: .{ .memory = true });
    }

    /// Publish executable mappings to peers running the same address space.
    pub fn syncSharedInstructions() void {
        syncInstructionCache();
        if (!sbi.remoteFenceI().isSuccess()) @panic("shared instruction synchronization failed");
    }

    /// Enables Supervisor timer, software (IPI), and external interrupt sources in `sie`.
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

/// Trap vector management, syscall frame accessors, and U-mode entry.
pub const Trap = struct {
    /// Saved register state at the trap boundary.
    pub const TrapFrame = trap.TrapFrame;
    /// Install the current CPU's trap entry point.
    pub const init = trap.init;
    /// Bind architecture-neutral trap handlers.
    pub const setHooks = trap.setHooks;
    /// Prepare a register image for the first user return.
    pub const initUserFrame = trap.initUserFrame;
    /// Resume a child with optional replacements for its stack and TLS.
    pub const cloneFrame = trap.cloneFrame;
    /// Read the system call number from a7.
    pub const syscallNumber = trap.syscallNumber;
    /// Read the argument registers a0 through a5.
    pub const syscallArgs = trap.syscallArgs;
    /// Write a system call result into the saved a0.
    pub const setSyscallResult = trap.setSyscallResult;
    /// Skip the completed ECALL instruction.
    pub const advanceSyscallPc = trap.advanceSyscallPc;
    /// Restore the saved context and leave supervisor mode.
    pub const returnToUser = trap.returnToUser;
};

/// RISC-V 64 Sv39/Sv48 hardware MMU namespace satisfying `hal.Mmu`.
pub const Mmu = riscv_mmu;

extern fn riscvSwitchContext(prev_sp_out: *usize, next_sp: usize) callconv(.c) void;
extern fn riscvThreadTrampoline() callconv(.c) noreturn;

/// RISC-V 64 callee-saved execution context switching satisfying `hal.Context`.
pub const Context = struct {
    /// The psABI frame pointer is one word above the saved return address.
    pub fn caller(fp: usize) cpu_types.Caller {
        const record: *const cpu_types.Caller = @ptrFromInt(fp - @sizeOf(cpu_types.Caller));
        return record.*;
    }

    /// Layout matching the 112-byte frame pushed by `context.S:riscvSwitchContext`.
    pub const SavedFrame = extern struct {
        ra: u64 = 0,
        s: [12]u64 = @splat(0),
        _pad: u64 = 0,
    };

    /// Initializes a synthetic callee-saved stack frame at `stack_top` for a new kernel thread.
    ///
    /// Returns the initial saved stack pointer ready to pass to `switchContext`.
    pub fn initKernelStack(
        stack_top: usize,
        entry_fn: *const fn (usize) void,
        arg: usize,
    ) usize {
        const aligned_top = stack_top & ~@as(usize, 0xF);
        const frame_addr = aligned_top - @sizeOf(SavedFrame);
        const frame: *SavedFrame = @ptrFromInt(frame_addr);
        frame.* = .{
            .ra = @intFromPtr(&riscvThreadTrampoline),
            .s = .{
                0, // s0 (fp) = 0 unwind root sentinel
                @intFromPtr(entry_fn), // s1 = entry_fn
                arg, // s2 = arg
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
            },
        };
        return frame_addr;
    }

    /// Switches execution context from `*prev_sp_out` to `next_sp`.
    pub inline fn switchContext(prev_sp_out: *usize, next_sp: usize) void {
        riscvSwitchContext(prev_sp_out, next_sp);
    }
};

/// Symmetric multiprocessing primitives backed by SBI `sPI` and Limine MP handoff.
pub const Smp = struct {
    /// Request an interprocessor interrupt through firmware.
    pub const sendIpi = riscv_smp.sendIpi;
    /// Release a secondary CPU through the boot handoff.
    pub const startSecondaryCpu = riscv_smp.startSecondaryCpu;
};

/// Monotonic time counter (`rdtime`) and SBI timer scheduling.
pub const Time = struct {
    /// Used only when firmware provides no timebase-frequency property.
    pub fn frequency() u64 {
        return 10_000_000;
    }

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
    /// Emit one byte through the SBI debug console.
    pub const writeByte = sbi.debugConsoleWriteByte;
};

/// Firmware poweroff fallback via SBI SRST.
pub const Power = struct {
    /// Report the final exit state to firmware and halt.
    pub fn shutdown(failed: bool) noreturn {
        sbi.systemReset(.shutdown, if (failed) .system_failure else .no_reason);
    }
};

/// Linux user context, handler setup and signal return.
pub const Signal = @import("signal.zig");
