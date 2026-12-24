//! Compile-time Dual-Layer Hardware Abstraction Layer (HAL) dispatcher.
//!
//! Layer 0 selects the architecture once for all CPUs and
//! statically verifies every required CPU/ISA namespace and signature at
//! compile time. Core kernel modules (`ke`, `mm`, `ob`, `ipc`) interact with
//! hardware exclusively through `hal` and never inspect `builtin.cpu.arch`.

const std = @import("std");
const build_options = @import("build_options");
const arch_impl = switch (build_options.arch) {
    .riscv64 => @import("arch/riscv64/mod.zig"),
    .aarch64 => @import("arch/aarch64/mod.zig"),
    .x86_64 => @import("arch/x86_64/mod.zig"),
};

/// Neutral CPU descriptors and boot contexts.
pub const cpu_types = @import("cpu.zig");
/// Shared mapping and frame allocation contracts.
pub const mmu_types = @import("mmu.zig");
/// Upward exception dispatch contracts.
pub const trap_types = @import("trap.zig");

comptime {
    verifyArchContract(arch_impl);
}

/// Architecture-specific user programs for integration tests.
pub const TestImages = if (build_options.ktest) arch_impl.TestImages else void;

/// CPU control, interrupt masking, and memory barrier primitives.
pub const Cpu = arch_impl.Cpu;

/// Local message interrupt delivery, used only after platform discovery.
pub const InterruptFile = if (@hasDecl(arch_impl, "InterruptFile")) arch_impl.InterruptFile else void;
/// GIC system registers are present only on CPUs providing this interface.
pub const Gic = if (@hasDecl(arch_impl, "Gic")) arch_impl.Gic else void;

/// Optional port space for firmware-discovered platform peripherals.
pub const Port = if (@hasDecl(arch_impl, "Port")) arch_impl.Port else void;
/// Optional per-CPU interrupt controller paired with platform IOAPICs.
pub const LocalApic = if (@hasDecl(arch_impl, "LocalApic")) arch_impl.LocalApic else void;

/// Stack extent a signal handler must preserve below the interrupted SP.
pub const signal_red_zone = if (@hasDecl(Signal, "red_zone")) Signal.red_zone else 0;
/// User address of the frame when the signal restorer enters the kernel.
pub const signalFrameAddress = if (@hasDecl(Signal, "framePointer")) Signal.framePointer else Signal.stackPointer;

/// Finalize self-relative ABI fields once the frame has a known user address.
pub fn prepareSignalFrame(frame: *Signal.Frame, address: u64, restorer: u64) void {
    if (@hasDecl(Signal, "prepare")) Signal.prepare(frame, address, restorer);
}

/// Target name exported by uname and the processor inventory.
pub const machine_name = @tagName(build_options.arch);

/// Accepted ELF machine code for native 64-bit user images.
pub const elf_machine: u16 = arch_impl.elf_machine;

/// Per-CPU register binding (`tp` on riscv64, `GS_BASE` on x86_64, `TPIDR_EL1` on aarch64).
pub const PerCpu = arch_impl.PerCpu;

/// Trap vector installation and architecture-neutral hook registration.
pub const Trap = arch_impl.Trap;
/// Architecture-specific Linux signal frame operations.
pub const Signal = arch_impl.Signal;

/// Hardware page table management and TLB invalidation.
pub const Mmu = arch_impl.Mmu;

/// Callee-saved thread execution context switching.
pub const Context = arch_impl.Context;

/// Symmetric multiprocessing bootstrap and Inter-Processor Interrupts.
pub const Smp = arch_impl.Smp;

/// Hardware monotonic timer counter and per-CPU tick programming.
pub const Time = arch_impl.Time;

/// Early emergency character console before platform MMIO UART discovery.
pub const Console = arch_impl.Console;

/// Platform poweroff / shutdown fallback provided by architecture firmware.
pub const Power = arch_impl.Power;

/// Statically validates that an architecture module satisfies the complete Cater HAL contract.
fn verifyArchContract(comptime Impl: type) void {
    if (@TypeOf(Impl.elf_machine) != u16 or Impl.elf_machine == 0)
        @compileError("HAL requires a nonzero 16-bit ELF machine code");
    const required_namespaces = [_][]const u8{
        "Cpu",
        "PerCpu",
        "Trap",
        "Mmu",
        "Context",
        "Smp",
        "Time",
        "Console",
        "Power",
    };
    inline for (required_namespaces) |ns| {
        if (!@hasDecl(Impl, ns)) {
            @compileError("HAL architecture implementation missing required namespace: " ++ ns);
        }
    }

    // Verify Cpu primitives.
    comptime {
        expectFn(Impl.Cpu.halt, &.{}, void);
        expectFn(Impl.Cpu.pause, &.{}, void);
        expectFn(Impl.Cpu.irqEnabled, &.{}, bool);
        expectFn(Impl.Cpu.enableCoreInterruptSources, &.{}, void);
        expectFn(Impl.Cpu.enableIrq, &.{}, void);
        expectFn(Impl.Cpu.disableIrq, &.{}, void);
        expectFn(Impl.Cpu.saveAndDisableIrq, &.{}, usize);
        expectFn(Impl.Cpu.restoreIrq, &.{usize}, void);
        expectFn(Impl.Cpu.memoryBarrier, &.{}, void);
        expectFn(Impl.Cpu.ioBarrier, &.{}, void);
        expectFn(Impl.Cpu.syncInstructionCache, &.{}, void);
        expectFn(Impl.Cpu.syncSharedInstructions, &.{}, void);
    }

    if (@hasDecl(Impl, "Gic")) {
        expectFn(Impl.Gic.enable, &.{}, void);
        expectFn(Impl.Gic.claim, &.{}, ?u32);
        expectFn(Impl.Gic.complete, &.{u32}, void);
    }
    if (@hasDecl(Impl, "InterruptFile")) {
        expectFn(Impl.InterruptFile.init, &.{u32}, void);
        expectFn(Impl.InterruptFile.setEnabled, &.{ u32, bool }, void);
        expectFn(Impl.InterruptFile.claim, &.{}, ?u32);
    }

    // Verify PerCpu primitives.
    comptime {
        expectFn(Impl.PerCpu.getPointer, &.{}, usize);
        expectFn(Impl.PerCpu.setPointer, &.{usize}, void);
    }

    // Verify Trap primitives.
    comptime {
        const TF = Impl.Trap.TrapFrame;
        expectFn(Impl.Trap.init, &.{}, void);
        expectFn(Impl.Trap.setHooks, &.{trap_types.TrapHooks}, void);
        expectFn(Impl.Trap.initUserFrame, &.{ u64, u64, u64 }, TF);
        expectFn(Impl.Trap.cloneFrame, &.{ *const TF, ?u64, ?u64 }, TF);
        expectFn(Impl.Trap.syscallNumber, &.{*const TF}, u64);
        expectFn(Impl.Trap.syscallArgs, &.{*const TF}, [6]u64);
        expectFn(Impl.Trap.setSyscallResult, &.{ *TF, i64 }, void);
        expectFn(Impl.Trap.advanceSyscallPc, &.{*TF}, void);
        expectFn(Impl.Trap.returnToUser, &.{ *TF, usize }, noreturn);
        if (@hasDecl(Impl.Trap, "setThreadPointer")) {
            expectFn(Impl.Trap.setThreadPointer, &.{ *TF, u64 }, void);
            expectFn(Impl.Trap.threadPointer, &.{*const TF}, u64);
        }
        const SignalImpl = Impl.Signal;
        const abi = @import("cater_abi").posix;
        expectFn(SignalImpl.stackPointer, &.{*const TF}, u64);
        if (@hasDecl(SignalImpl, "framePointer")) expectFn(SignalImpl.framePointer, &.{*const TF}, u64);
        if (@hasDecl(SignalImpl, "prepare")) expectFn(SignalImpl.prepare, &.{ *SignalImpl.Frame, u64, u64 }, void);
        expectFn(SignalImpl.restart, &.{ *TF, u64 }, void);
        expectFn(SignalImpl.save, &.{ *const TF, *SignalImpl.Frame, abi.SigInfo, u64, abi.SigStack }, void);
        expectFn(SignalImpl.enter, &.{ *TF, u64, u64, u64, u32 }, void);
        expectFn(SignalImpl.restore, &.{ *TF, *const SignalImpl.Frame, u64, u64 }, bool);
    }

    // Shared kernel mappings can outlive the address space of their creator.
    comptime {
        const Root = Impl.Mmu.PageTableRoot;
        if (@hasDecl(Impl.Mmu, "currentRoot")) expectFn(Impl.Mmu.currentRoot, &.{}, Root);
        expectFn(Root.isActive, &.{Root}, bool);
        expectFn(Root.activate, &.{Root}, void);
        expectFn(Impl.Context.caller, &.{usize}, cpu_types.Caller);
        expectFn(Impl.Context.initKernelStack, &.{ usize, *const fn (usize) void, usize }, usize);
        expectFn(Impl.Context.switchContext, &.{ *usize, usize }, void);
        expectFn(Root.prepare4k, &.{ Root, Impl.Mmu.VirtAddr, mmu_types.FrameAllocFn }, mmu_types.MapError!void);
        expectFn(Impl.Mmu.flushLocalAll, &.{}, void);
        expectFn(Impl.Mmu.flushLocal, &.{Impl.Mmu.VirtAddr}, void);
        expectFn(Impl.Mmu.flushShared, &.{ Impl.Mmu.VirtAddr, usize }, void);
    }

    // Verify Time primitives.
    comptime {
        expectFn(Impl.Time.frequency, &.{}, u64);
        expectFn(Impl.Time.readCounter, &.{}, u64);
        expectFn(Impl.Time.setNextEvent, &.{u64}, void);
    }

    // Verify Console & Power primitives.
    comptime {
        expectFn(Impl.Console.writeByte, &.{u8}, void);
        expectFn(Impl.Power.shutdown, &.{bool}, noreturn);
    }

    // Verify SMP primitives.
    comptime {
        expectFn(Impl.Smp.sendIpi, &.{u64}, void);
        expectFn(Impl.Smp.startSecondaryCpu, &.{ cpu_types.CpuDescriptor, *const cpu_types.SecondaryBootContext }, bool);
    }
}

fn expectFn(comptime func: anytype, comptime expected_params: []const type, comptime expected_ret: type) void {
    const info = @typeInfo(@TypeOf(func));
    if (info != .@"fn") @compileError("Expected HAL contract member to be a function");
    const fn_info = info.@"fn";
    if (fn_info.return_type != expected_ret) {
        @compileError("HAL function return type mismatch");
    }
    if (fn_info.param_types.len != expected_params.len) {
        @compileError("HAL function parameter count mismatch");
    }
    inline for (expected_params, 0..) |param_type, idx| {
        if (fn_info.param_types[idx] != param_type) {
            @compileError("HAL function parameter type mismatch");
        }
    }
}
