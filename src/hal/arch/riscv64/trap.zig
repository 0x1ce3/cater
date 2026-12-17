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

/// Full architectural register state saved by `trap_entry.S` (288 bytes).
pub const TrapFrame = extern struct {
    regs: [32]u64,
    sstatus: u64,
    sepc: u64,
    stval: u64,
    scause: u64,
};

comptime {
    std.debug.assert(@sizeOf(TrapFrame) == 288);
    std.debug.assert(@offsetOf(TrapFrame, "sstatus") == 256);
    std.debug.assert(@offsetOf(TrapFrame, "sepc") == 264);
    std.debug.assert(@offsetOf(TrapFrame, "stval") == 272);
    std.debug.assert(@offsetOf(TrapFrame, "scause") == 280);
}

extern fn riscvTrapVector() callconv(.c) void;

var active_hooks: trap_types.TrapHooks = .{};

/// Installs the S-mode Direct-mode trap vector and clears `sscratch` for the calling hart.
pub fn init() void {
    csr.writeSscratch(0);
    const vec_addr = @intFromPtr(&riscvTrapVector);
    std.debug.assert((vec_addr & 0x3) == 0);
    csr.writeStvec(vec_addr); // Low two bits 00 = Direct mode
}

/// Registers Layer 1 upward dispatch callbacks for interrupts and exceptions.
pub fn setHooks(hooks: trap_types.TrapHooks) void {
    active_hooks = hooks;
}

/// C-ABI dispatcher invoked by `trap_entry.S` on every S-mode trap.
export fn riscvTrapDispatch(frame: *TrapFrame) callconv(.c) *TrapFrame {
    const is_interrupt = (frame.scause >> 63) != 0;
    const code = frame.scause & ((@as(u64, 1) << 63) - 1);

    if (is_interrupt) {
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
        if (active_hooks.on_irq_exit) |cb| cb();
        return frame;
    }

    const from_user = (frame.sstatus & csr.Sstatus.spp) == 0;
    const kind: trap_types.TrapKind = switch (code) {
        2 => .illegal_instruction,
        3 => .breakpoint,
        8 => .syscall,
        12 => .page_fault_exec,
        13 => .page_fault_read,
        15 => .page_fault_write,
        else => .other_exception,
    };

    const info = trap_types.TrapInfo{
        .kind = kind,
        .raw_cause = frame.scause,
        .fault_addr = frame.stval,
        .instruction_ptr = frame.sepc,
        .from_user = from_user,
    };

    if (active_hooks.on_exception) |cb| {
        if (cb(info)) return frame;
    }

    // Fatal unhandled synchronous exception: dump registers before panicking.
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
