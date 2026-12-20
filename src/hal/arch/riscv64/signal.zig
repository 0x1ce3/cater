//! Layer 0 RISC-V Linux signal frames. Only the trapping thread may edit
//! its register image. No privileged state crosses the userspace boundary.

const std = @import("std");
const abi = @import("../../../abi/posix.zig");
const trap = @import("trap.zig");
const csr = @import("csr.zig");

/// Read-only executable restorer for architectures without SA_RESTORER.
/// Load a7 with __NR_rt_sigreturn, issue ecall and trap on unexpected return.
pub const trampoline = std.mem.asBytes(&[_]u32{ (abi.Sys.rt_sigreturn << 20) | 0x893, 0x73, 0 });

/// Linux rt_sigframe for the RV64 integer and double-precision extensions.
/// The reserved space extends the mask to 128 bytes and fpregs to the size
/// of the quad-precision union. The final extension header must stay zero.
pub const Frame = extern struct {
    info: abi.SigInfo,
    flags: u64 = 0,
    link: u64 = 0,
    stack: abi.SigStack,
    mask: u64,
    _reserved: [128]u8 = @splat(0),
    regs: [32]u64 align(16),
    fp: [32]u64,
    fcsr: u32,
    _unused: [256]u8 = @splat(0),
    _extra: [3]u32 = @splat(0),
};

comptime {
    std.debug.assert(@offsetOf(Frame, "flags") == 128);
    std.debug.assert(@offsetOf(Frame, "mask") == 168);
    std.debug.assert(@offsetOf(Frame, "regs") == 304);
    std.debug.assert(@offsetOf(Frame, "fp") == 560);
    std.debug.assert(@sizeOf(Frame) == 1088);
}

/// User stack pointer at syscall or interrupt entry.
pub fn stackPointer(tf: *const trap.TrapFrame) u64 {
    return tf.regs[2];
}

/// Re-execute the original ecall. Only a0 and the PC changed on entry.
pub fn restart(tf: *trap.TrapFrame, arg0: u64) void {
    tf.sepc -= 4;
    tf.regs[10] = arg0;
}

/// Copy only user-visible registers to the saved machine context.
pub fn save(tf: *const trap.TrapFrame, frame: *Frame, info: abi.SigInfo, mask: u64, stack: abi.SigStack) void {
    frame.* = .{
        .info = info,
        .stack = stack,
        .mask = mask,
        .regs = tf.regs,
        .fp = tf.fp,
        .fcsr = @truncate(tf.fcsr),
    };
    frame.regs[0] = tf.sepc;
}

/// Enter a three-argument handler. Traditional handlers ignore a1 and a2.
pub fn enter(tf: *trap.TrapFrame, sp: u64, handler: u64, restorer: u64, sig: u32) void {
    tf.regs[1] = restorer;
    tf.regs[2] = sp;
    tf.regs[10] = sig;
    tf.regs[11] = sp;
    tf.regs[12] = sp + @offsetOf(Frame, "flags");
    tf.sepc = handler;
}

/// Reject unknown extensions and rebuild supervisor CSRs from constants.
pub fn restore(tf: *trap.TrapFrame, frame: *const Frame, min: u64, max: u64) bool {
    const pc = frame.regs[0];
    if (pc < min or pc >= max or pc & 1 != 0 or frame.regs[2] >= max) return false;
    if (!std.mem.allEqual(u32, &frame._extra, 0)) return false;
    tf.regs = frame.regs;
    tf.regs[0] = 0;
    tf.sepc = pc;
    tf.sstatus = csr.Sstatus.spie | csr.Sstatus.fs_initial;
    tf.fp = frame.fp;
    tf.fcsr = frame.fcsr & 0xff;
    return true;
}
