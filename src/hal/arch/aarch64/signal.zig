//! Layer 0 Linux AArch64 rt_sigframe. Only the current task edits the
//! trap frame. Signal return cannot import privileged state or control TLS.

const std = @import("std");
const abi = @import("../../../abi/posix.zig");
const TrapFrame = @import("trap.zig").TrapFrame;
const fpsimd_magic = 0x46508001;
const fpsimd_size = 528;
const nzcv: u64 = 0xf0000000;

/// mov x8, __NR_rt_sigreturn followed by svc and a failure breakpoint.
pub const trampoline = std.mem.asBytes(&[_]u32{ 0xd2800008 | (abi.Sys.rt_sigreturn << 5), 0xd4000001, 0xd4200000 });

/// Linux siginfo, ucontext and the 16-byte aligned 4 KiB extension area.
pub const Frame = extern struct {
    info: abi.SigInfo,
    flags: u64 = 0,
    link: u64 = 0,
    stack: abi.SigStack,
    mask: u64,
    mask_padding: [128]u8 = @splat(0),
    fault: u64,
    x: [31]u64,
    sp: u64,
    pc: u64,
    state: u64,
    padding: u64 = 0,
    magic: u32 = fpsimd_magic,
    size: u32 = fpsimd_size,
    fpsr: u32,
    fpcr: u32,
    simd: [32][2]u64,
    extensions: [4096 - fpsimd_size]u8 = @splat(0),
};

comptime {
    std.debug.assert(@offsetOf(Frame, "mask") == 168);
    std.debug.assert(@offsetOf(Frame, "fault") == 304);
    std.debug.assert(@offsetOf(Frame, "magic") == 592);
    std.debug.assert(@sizeOf(Frame) == 4688);
}

/// Return the EL0 stack at exception entry.
pub fn stackPointer(tf: *const TrapFrame) u64 {
    return tf.sp;
}

/// Restart an interrupted SVC with its original first argument.
pub fn restart(tf: *TrapFrame, arg: u64) void {
    tf.pc -= 4;
    tf.x[0] = arg;
}

/// Export only user state. Do not disclose the last kernel fault address.
pub fn save(tf: *const TrapFrame, frame: *Frame, info: abi.SigInfo, mask: u64, stack: abi.SigStack) void {
    frame.* = .{
        .info = info,
        .stack = stack,
        .mask = mask,
        .fault = if (info.signo == abi.SIGSEGV or info.signo == abi.SIGBUS) info.sender else 0,
        .x = tf.x,
        .sp = tf.sp,
        .pc = tf.pc,
        .state = tf.state & nzcv,
        .fpsr = @truncate(tf.fpsr),
        .fpcr = @truncate(tf.fpcr),
        .simd = tf.simd,
    };
}

/// Pass siginfo and ucontext as the trailing AAPCS64 arguments.
pub fn enter(tf: *TrapFrame, sp: u64, handler: u64, restorer: u64, sig: u32) void {
    tf.x[0] = sig;
    tf.x[1] = sp;
    tf.x[2] = sp + @offsetOf(Frame, "flags");
    tf.x[30] = restorer;
    tf.sp = sp;
    tf.pc = handler;
}

/// Reject malformed extension records and restore only EL0t with NZCV.
pub fn restore(tf: *TrapFrame, frame: *const Frame, min: u64, max: u64) bool {
    if (frame.pc < min or frame.pc >= max or frame.pc & 3 != 0 or frame.sp >= max or frame.sp & 15 != 0) return false;
    if (frame.magic != fpsimd_magic or frame.size != fpsimd_size or !std.mem.allEqual(u8, frame.extensions[0..8], 0)) return false;
    if (frame.state & ~nzcv != 0) return false;
    tf.x = frame.x;
    tf.sp = frame.sp;
    tf.pc = frame.pc;
    tf.state = frame.state;
    tf.fpsr = frame.fpsr;
    tf.fpcr = frame.fpcr;
    tf.simd = frame.simd;
    return true;
}

test "AArch64 signal restore retains TLS and rejects privileged returns" {
    const t = std.testing;
    const trap = @import("trap.zig");
    var parent = trap.initUserFrame(0x1234, 0x9000, 8);
    parent.tls = 12;
    parent.simd[3] = .{ 42, 43 };
    parent.x[8] = 129;
    var child = trap.cloneThreadFrame(&parent, 0x8000, 22);
    try t.expectEqual(0, child.x[0]);
    try t.expectEqual(12, parent.tls);
    restart(&child, 8);
    try t.expectEqual(0x1230, child.pc);
    try t.expectEqual(8, child.x[0]);
    var frame: Frame = undefined;
    save(&child, &frame, .{ .signo = abi.SIGUSR1 }, 4, .{});
    enter(&child, 0x5000, 0x2000, 0x3000, abi.SIGUSR1);
    try t.expectEqual(0x5080, child.x[2]);
    try t.expectEqual(0x3000, child.x[30]);
    child.simd[3] = @splat(0);
    frame.state = 5;
    try t.expect(!restore(&child, &frame, 4096, 0x10000));
    frame.state = 0;
    frame.magic = 0;
    try t.expect(!restore(&child, &frame, 4096, 0x10000));
    frame.magic = fpsimd_magic;
    try t.expect(restore(&child, &frame, 4096, 0x10000));
    try t.expectEqual(22, child.tls);
    try t.expectEqual(43, child.simd[3][1]);
    try t.expectEqual(0x8000, child.sp);
}
