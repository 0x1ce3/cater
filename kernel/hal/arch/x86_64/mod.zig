//! Layer 0 x86-64 CPU contract. Each logical processor owns its GS binding,
//! descriptor tables, exception stack and local APIC register bank. Platform
//! discovery and legacy I/O port selection stay in the board drivers.

const std = @import("std");
const cpu = @import("../../cpu.zig");

/// ELF EM_X86_64.
pub const elf_machine: u16 = 62;
/// Ring-three test programs copied only by the test kernel.
pub const TestImages = @import("test_images.zig");
/// Privileged CPU operations and IF management.
pub const Cpu = @import("cpu.zig");
/// Long-mode hardware exception and SYSCALL entry points.
pub const Trap = @import("trap.zig");
/// Four-level translation descriptors and synchronous TLB invalidation.
pub const Mmu = @import("mmu.zig");
/// Architectural local APIC interface.
pub const LocalApic = @import("apic.zig");

/// The board owns the port numbers. Only these instructions reside in the HAL.
pub const Port = struct {
    /// Order device input against memory accesses.
    pub inline fn read(comptime T: type, port: u16) T {
        const instruction = switch (T) {
            u8 => "inb %%dx, %%al",
            u16 => "inw %%dx, %%ax",
            u32 => "inl %%dx, %%eax",
            else => @compileError("invalid port width"),
        };
        return asm volatile (instruction
            : [_] "={ax}" (-> T),
            : [_] "{dx}" (port),
            : .{ .memory = true });
    }

    /// Order preceding memory writes before the port output.
    pub inline fn write(comptime T: type, port: u16, value: T) void {
        const instruction = switch (T) {
            u8 => "outb %%al, %%dx",
            u16 => "outw %%ax, %%dx",
            u32 => "outl %%eax, %%dx",
            else => @compileError("invalid port width"),
        };
        asm volatile (instruction
            :
            : [_] "{dx}" (port),
              [_] "{ax}" (value),
            : .{ .memory = true });
    }
};

/// GS-based kernel CPU binding independent of the user's FS thread pointer.
pub const PerCpu = struct {
    /// Fetch the CPU binding.
    pub const getPointer = Cpu.getPointer;
    /// Establish the local CPU slot before enabling traps.
    pub const setPointer = Cpu.setPointer;
};

extern fn pcSwitchContext(prev: *usize, next: usize) callconv(.c) void;
extern fn pcThreadTrampoline() callconv(.c) noreturn;

/// System V kernel stack frames. No kernel thread uses the red zone.
pub const Context = struct {
    /// The saved RBP is followed by the return PC.
    pub fn caller(fp: usize) cpu.Caller {
        const pair: *const cpu.Caller = @ptrFromInt(fp);
        return pair.*;
    }

    /// Build a suspended context with entry and argument in R12 and R13.
    pub fn initKernelStack(top: usize, entry: *const fn (usize) void, arg: usize) usize {
        const sp = std.mem.alignBackward(usize, top, 16) - 56;
        const regs: *[7]usize = @ptrFromInt(sp);
        regs.* = .{ 0, 0, arg, @intFromPtr(entry), 0, 0, @intFromPtr(&pcThreadTrampoline) };
        return sp;
    }

    /// Transfer the scheduler's run-queue lock to the incoming stack.
    pub inline fn switchContext(prev: *usize, next: usize) void {
        pcSwitchContext(prev, next);
    }
};

/// Timestamp counter and calibrated local one-shot timer.
pub const Time = struct {
    /// Sample the BSP calibration.
    pub const frequency = LocalApic.frequency;
    /// Read a serialized timestamp.
    pub const readCounter = LocalApic.counter;
    /// Program an absolute deadline in timestamp units.
    pub const setNextEvent = LocalApic.setNextEvent;
};

extern fn pcStartCpu(ctx: *const cpu.SecondaryBootContext, stack: usize, root: u64) callconv(.c) noreturn;

/// APs enter the scheduler only after the kernel root and descriptors are active.
pub const Smp = struct {
    /// Deliver a fixed-vector scheduler interrupt.
    pub const sendIpi = LocalApic.sendIpi;

    /// Release one firmware CPU with a private launch context.
    pub fn startSecondaryCpu(desc: cpu.CpuDescriptor, ctx: *const cpu.SecondaryBootContext) bool {
        if (desc.is_bsp or desc.arch_id != ctx.arch_id) return false;
        return @import("../../../boot/limine.zig").wakeSecondaryCpu(desc, secondary, @intFromPtr(ctx));
    }

    fn secondary(arg: usize) callconv(.c) noreturn {
        const ctx: *const cpu.SecondaryBootContext = @ptrFromInt(arg);
        pcStartCpu(ctx, ctx.stack_top, ctx.kernel_pt_root_phys.value);
    }
};

/// Establish the CPU register and system call target on the guarded stack.
export fn pcSecondaryMain(ctx: *const cpu.SecondaryBootContext) callconv(.c) noreturn {
    PerCpu.setPointer(ctx.per_cpu_ptr);
    Trap.init();
    ctx.entry_fn(ctx.cpu_id);
}

/// Retain early output until the board installs its UART.
pub const Console = @import("../../early_console.zig");

/// Firmware shutdown is attempted by the platform before this last resort.
pub const Power = struct {
    /// Park a CPU that cannot reach the firmware poweroff control.
    pub fn shutdown(_: bool) noreturn {
        Cpu.disableIrq();
        while (true) Cpu.halt();
    }
};
