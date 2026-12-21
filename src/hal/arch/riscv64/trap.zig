//! RISC-V 64 S-mode trap frame layout and interrupt/exception dispatcher.
//!
//! Installs `riscvTrapVector` into `stvec`, translates `scause` codes into
//! architecture-neutral `hal.trap.TrapInfo`, and invokes registered kernel
//! hooks. Unhandled synchronous traps print full register dumps and trigger a
//! kernel panic.

const std = @import("std");
const csr = @import("csr.zig");
const trap_types = @import("../../trap.zig");
const log = @import("../../../ke/log.zig");

/// Full architectural register state saved by `trap_entry.S` (560 bytes).
pub const TrapFrame = extern struct {
    regs: [32]u64,
    sstatus: u64,
    sepc: u64,
    stval: u64,
    scause: u64,
    fp: [32]u64,
    fcsr: u64,
    reserved: u64,
};

comptime {
    std.debug.assert(@sizeOf(TrapFrame) == 560);
    std.debug.assert(@offsetOf(TrapFrame, "sstatus") == 256);
    std.debug.assert(@offsetOf(TrapFrame, "sepc") == 264);
    std.debug.assert(@offsetOf(TrapFrame, "stval") == 272);
    std.debug.assert(@offsetOf(TrapFrame, "scause") == 280);
    std.debug.assert(@offsetOf(TrapFrame, "fp") == 288);
    std.debug.assert(@offsetOf(TrapFrame, "fcsr") == 544);
}

extern fn riscvTrapVector() callconv(.c) void;
extern fn riscvRunIrq(stack_top: usize, frame: *const TrapFrame) callconv(.c) void;
extern fn riscvReturnToUser(src_frame: *const TrapFrame, trap_stack_top: usize) callconv(.c) noreturn;

var active_hooks: trap_types.TrapHooks = .{};

/// Installs the S-mode Direct-mode trap vector and clears `sscratch` for the calling hart.
pub fn init() void {
    csr.writeSscratch(0);
    const vec_addr = @intFromPtr(&riscvTrapVector);
    std.debug.assert((vec_addr & 0x3) == 0);
    csr.writeStvec(vec_addr); // Low two bits 00 = Direct mode
}

/// Registers Layer 1/4 upward dispatch callbacks for interrupts, syscalls, and exceptions.
pub fn setHooks(hooks: trap_types.TrapHooks) void {
    active_hooks = hooks;
}

/// Constructs an initial U-mode `TrapFrame` (`SPP=0`, `SUM=0`, `SPIE=1`, `SIE=0`).
pub fn initUserFrame(entry_pc: u64, user_sp: u64, arg0: u64) TrapFrame {
    var frame: TrapFrame = std.mem.zeroes(TrapFrame);
    frame.regs[2] = user_sp; // sp
    frame.regs[10] = arg0; // a0
    // SPP=0 (return to U-mode), SPIE=1 (enable interrupts upon sret), SUM=0 (S-mode cannot touch U pages).
    frame.sstatus = csr.Sstatus.spie | csr.Sstatus.fs_initial;
    frame.sepc = entry_pc;
    return frame;
}

/// Duplicates a parent `TrapFrame` for `fork`/`clone` with child syscall return `a0 = 0`.
pub fn cloneForkFrame(parent: *const TrapFrame) TrapFrame {
    var child = parent.*;
    child.regs[10] = 0; // Child receives 0 from fork/clone
    return child;
}

/// Start a new user thread at the instruction following clone. Only the
/// saved user tp changes. Trap entry still restores the kernel's per-CPU tp.
pub fn cloneThreadFrame(parent: *const TrapFrame, stack: u64, tls: ?u64) TrapFrame {
    var child = cloneForkFrame(parent);
    child.regs[2] = stack;
    if (tls) |pointer| child.regs[4] = pointer;
    return child;
}

/// Returns the syscall number (`a7` / `x17`) from a saved U-mode `TrapFrame`.
pub fn syscallNumber(frame: *const TrapFrame) u64 {
    return frame.regs[17];
}

/// Returns the 6 Linux RISC-V syscall arguments (`a0..a5` / `x10..x15`).
pub fn syscallArgs(frame: *const TrapFrame) [6]u64 {
    return .{
        frame.regs[10],
        frame.regs[11],
        frame.regs[12],
        frame.regs[13],
        frame.regs[14],
        frame.regs[15],
    };
}

/// Stores the signed syscall return value into `a0` (`x10`).
pub fn setSyscallResult(frame: *TrapFrame, result: i64) void {
    frame.regs[10] = @bitCast(result);
}

/// Advances the saved program counter past the 4-byte `ecall` instruction (`sepc += 4`).
pub fn advanceSyscallPc(frame: *TrapFrame) void {
    frame.sepc += 4;
}

/// Transitions the calling thread into hardware U-mode from `src_frame` using `trap_stack_top`.
pub fn returnToUser(src_frame: *TrapFrame, trap_stack_top: usize) noreturn {
    _ = csr.clearSstatus(csr.Sstatus.sie);
    if (active_hooks.on_user_return) |cb| cb(src_frame);
    riscvReturnToUser(src_frame, trap_stack_top);
}

// Only nonblocking interrupt handlers run on the shared per-hart stack.
export fn riscvDispatchIrq(frame: *const TrapFrame) callconv(.c) void {
    const code = frame.scause & ((@as(u64, 1) << 63) - 1);
    switch (code) {
        1 => {
            // Supervisor Software Interrupt (IPI): clear pending bit first.
            csr.clearSip(csr.Sie.ssie);
            if (active_hooks.on_software_ipi) |cb| cb();
        },
        5 => {
            // Supervisor Timer Interrupt.
            if (active_hooks.on_timer_irq) |cb| cb();
        },
        9 => {
            // Supervisor External Interrupt (PLIC).
            if (active_hooks.on_external_irq) |cb| cb();
        },
        else => {
            log.warn(.hal, "Unhandled RISC-V interrupt code={d} sepc=0x{x:0>16}", .{ code, frame.sepc });
        },
    }
}

/// C-ABI dispatcher invoked by `trap_entry.S` on every S-mode trap.
export fn riscvTrapDispatch(frame: *TrapFrame) callconv(.c) *TrapFrame {
    const from_user = (frame.sstatus & csr.Sstatus.spp) == 0;
    if (from_user) {
        if (active_hooks.on_user_trap) |cb| cb();
    }
    defer if (from_user) {
        if (active_hooks.on_user_return) |cb| cb(frame);
    };
    const is_interrupt = (frame.scause >> 63) != 0;
    const code = frame.scause & ((@as(u64, 1) << 63) - 1);

    if (is_interrupt) {
        // Switch back before any hook can yield, deliver a signal or exit.
        if (active_hooks.irq_stack_top) |top| {
            riscvRunIrq(top(), frame);
        } else {
            riscvDispatchIrq(frame);
        }
        if (active_hooks.on_irq_exit) |cb| cb();
        return frame;
    }

    const kind: trap_types.TrapKind = switch (code) {
        2 => .illegal_instruction,
        3 => .breakpoint,
        8 => .syscall,
        12 => .page_fault_exec,
        13 => .page_fault_read,
        15 => .page_fault_write,
        else => .other_exception,
    };

    if (from_user and kind == .syscall) {
        if (active_hooks.on_syscall) |cb| {
            cb(@ptrCast(frame));
            if (active_hooks.on_irq_exit) |exit_cb| exit_cb();
            return frame;
        }
    }

    const info = trap_types.TrapInfo{
        .kind = kind,
        .raw_cause = frame.scause,
        .fault_addr = frame.stval,
        .instruction_ptr = frame.sepc,
        .from_user = from_user,
    };

    if (active_hooks.on_exception) |cb| {
        if (cb(info, @ptrCast(frame))) {
            if (active_hooks.on_irq_exit) |exit_cb| exit_cb();
            return frame;
        }
    }

    unhandled(frame, kind);
}

// Keep register formatting out of the stack frame of every trap.
noinline fn unhandled(frame: *const TrapFrame, kind: trap_types.TrapKind) noreturn {
    log.enterEmergencyMode();
    log.printRaw(
        "\r\n[TRAP] Unhandled RISC-V exception: kind={s} scause=0x{x:0>16} sepc=0x{x:0>16} stval=0x{x:0>16} sstatus=0x{x:0>16}\r\n",
        .{ @tagName(kind), frame.scause, frame.sepc, frame.stval, frame.sstatus },
    );
    log.printRaw(
        "  ra=0x{x:0>16} sp=0x{x:0>16} tp=0x{x:0>16} s0=0x{x:0>16}\r\n",
        .{ frame.regs[1], frame.regs[2], frame.regs[4], frame.regs[8] },
    );
    log.printRaw(
        "  a0=0x{x:0>16} a1=0x{x:0>16} a2=0x{x:0>16} a3=0x{x:0>16}\r\n",
        .{ frame.regs[10], frame.regs[11], frame.regs[12], frame.regs[13] },
    );
    @panic("unhandled supervisor exception");
}
