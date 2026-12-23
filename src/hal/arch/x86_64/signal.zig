//! Layer 0 Linux x86-64 rt_sigframe and restart support. Only the current
//! thread edits its saved registers. Validate user-controlled FP and control
//! fields before returning through FXRSTOR and IRETQ.

const std = @import("std");
const abi = @import("../../../abi/posix.zig");
const trap = @import("trap.zig");
const TrapFrame = trap.TrapFrame;

/// mov eax, __NR_rt_sigreturn followed by syscall and ud2.
pub const trampoline = &[_]u8{ 0xb8, 15, 0, 0, 0, 0x0f, 0x05, 0x0f, 0x0b };
/// A signal must preserve the 128 bytes below the interrupted user stack.
pub const red_zone = 128;

const Machine = extern struct {
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,
    rdi: u64,
    rsi: u64,
    rbp: u64,
    rbx: u64,
    rdx: u64,
    rax: u64,
    rcx: u64,
    sp: u64,
    pc: u64,
    flags: u64,
    cs: u16 = 0x23,
    gs: u16 = 0,
    fs: u16 = 0,
    ss: u16 = 0x1b,
    err: u64,
    trapno: u64,
    oldmask: u64,
    cr2: u64,
    fpstate: u64 = 0,
    reserved: [8]u64 = @splat(0),
};

/// An eight-byte prefix keeps the return address at RSP mod 16 = 8.
/// After RET the restorer sees the ucontext at the top of the stack.
pub const Frame = extern struct {
    prefix: u64 = 0,
    restorer: u64 = 0,
    flags: u64 = 0,
    link: u64 = 0,
    stack: abi.SigStack,
    machine: Machine,
    mask: u64,
    info: abi.SigInfo,
    fp: [512]u8,
};

comptime {
    std.debug.assert(@sizeOf(Machine) == 256);
    std.debug.assert(@offsetOf(Frame, "machine") == 56);
    std.debug.assert(@offsetOf(Frame, "info") == 320);
    std.debug.assert(@offsetOf(Frame, "fp") == 448);
}

/// Inspect the actual interrupted stack pointer for sigaltstack.
pub fn stackPointer(tf: *const TrapFrame) u64 {
    return tf.sp;
}

/// Recover the aligned frame base from the post-RET stack.
pub fn framePointer(tf: *const TrapFrame) u64 {
    return tf.sp -| @offsetOf(Frame, "flags");
}

/// Re-execute the two-byte SYSCALL with its original number and argument.
pub fn restart(tf: *TrapFrame, arg: u64) void {
    tf.pc -= 2;
    tf.rax = tf.err;
    tf.rdi = arg;
}

const regs = .{ "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "rdi", "rsi", "rbp", "rbx", "rdx", "rax", "rcx", "sp", "pc" };

/// Export the interrupted user context without exposing kernel fault state.
pub fn save(tf: *const TrapFrame, frame: *Frame, info: abi.SigInfo, mask: u64, stack: abi.SigStack) void {
    var mc = std.mem.zeroes(Machine);
    inline for (regs) |field| @field(mc, field) = @field(tf, field);
    mc.flags = tf.flags;
    mc.cs = 0x23;
    mc.ss = 0x1b;
    mc.oldmask = mask;
    if (tf.vector < 32) {
        mc.trapno = tf.vector;
        mc.err = tf.err;
        if (tf.vector == 14) mc.cr2 = tf.cr2;
    }
    frame.* = .{ .stack = stack, .machine = mc, .mask = mask, .info = info, .fp = tf.fp };
}

/// Materialize self-relative addresses only after selecting the user stack.
pub fn prepare(frame: *Frame, sp: u64, restorer: u64) void {
    frame.restorer = restorer;
    frame.machine.fpstate = sp + @offsetOf(Frame, "fp");
}

/// Pass the SysV arguments in RDI, RSI and RDX, with DF clear.
pub fn enter(tf: *TrapFrame, sp: u64, handler: u64, _: u64, sig: u32) void {
    tf.rdi = sig;
    tf.rsi = sp + @offsetOf(Frame, "info");
    tf.rdx = sp + @offsetOf(Frame, "flags");
    tf.sp = sp + @offsetOf(Frame, "restorer");
    tf.pc = handler;
    tf.flags = 0x202;
    tf.rax = 0;
}

/// Never accept a privileged selector, noncanonical address or invalid MXCSR.
pub fn restore(tf: *TrapFrame, frame: *const Frame, min: u64, max: u64) bool {
    const mc = frame.machine;
    if (mc.pc < min or mc.pc >= max or mc.sp >= max or mc.cs != 0x23 or mc.ss != 0x1b) return false;
    if (mc.fpstate != framePointer(tf) +| @offsetOf(Frame, "fp")) return false;
    if (std.mem.readInt(u32, frame.fp[24..28], .little) & 0xffff0000 != 0) return false;
    inline for (regs) |field| @field(tf, field) = @field(mc, field);
    tf.flags = (mc.flags & 0x240dd5) | 0x202;
    tf.fp = frame.fp;
    return true;
}

test "x86 signal frames preserve the red zone and reject invalid FP state and selectors" {
    const t = std.testing;
    var tf = trap.initUserFrame(0x401000, 0x8008, 17);
    tf.rax = 20;
    tf.fs = 0x4000;
    trap.setSyscallResult(&tf, -4);
    restart(&tf, 17);
    try t.expectEqual(20, tf.rax);
    var frame: Frame = undefined;
    save(&tf, &frame, .{ .signo = abi.SIGUSR1 }, 0, .{});
    const base = std.mem.alignBackward(u64, tf.sp - red_zone - @sizeOf(Frame), 16);
    prepare(&frame, base, 0x3000);
    enter(&tf, base, 0x4000, 0x3000, abi.SIGUSR1);
    try t.expectEqual(8, tf.sp % 16);
    try t.expect(base + @sizeOf(Frame) <= 0x8008 - red_zone);
    tf.sp += 8;
    frame.machine.cs = 8;
    try t.expect(!restore(&tf, &frame, 4096, 0x800000));
    frame.machine.cs = 0x23;
    frame.fp[27] = 0xff;
    try t.expect(!restore(&tf, &frame, 4096, 0x800000));
    frame.fp[27] = 0;
    try t.expect(restore(&tf, &frame, 4096, 0x800000));
    try t.expectEqual(0x400ffe, tf.pc);
    try t.expectEqual(0x4000, tf.fs);
}
