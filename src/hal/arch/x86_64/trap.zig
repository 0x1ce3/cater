//! Layer 0 long-mode exception handling. CPU-local state is protected by
//! IF while the hardware frame remains on the owning thread's kernel stack.
//! Only the hard IRQ callbacks may run on the separate per-CPU IRQ stack.

const std = @import("std");
const cpu = @import("cpu.zig");
const apic = @import("apic.zig");
const types = @import("../../trap.zig");

/// Linux signal frames and interrupted system calls.
pub const Signal = @import("signal.zig");
/// Install the current CPU's IDT, TSS and system call entry.
pub const init = cpu.init;

/// Mirrors the pushed register order. The assembly provides 16-byte
/// alignment for FXSAVE even when a thread owns a less aligned copy.
pub const TrapFrame = extern struct {
    fp: [512]u8,
    fs: u64,
    cr2: u64,
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rdi: u64,
    rsi: u64,
    rbp: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    vector: u64,
    err: u64,
    pc: u64,
    cs: u64,
    flags: u64,
    sp: u64,
    ss: u64,
};

comptime {
    std.debug.assert(@offsetOf(TrapFrame, "fs") == 512);
    std.debug.assert(@offsetOf(TrapFrame, "r15") == 528);
    std.debug.assert(@offsetOf(TrapFrame, "vector") == 648);
    std.debug.assert(@offsetOf(TrapFrame, "cs") == 672);
    std.debug.assert(@sizeOf(TrapFrame) == 704);
    if (!@import("builtin").is_test) {
        @export(&pcTrapDispatch, .{ .name = "pcTrapDispatch" });
        @export(&pcDispatchIrq, .{ .name = "pcDispatchIrq" });
    }
}

extern fn pcReturnToUser(frame: *const TrapFrame, top: usize) callconv(.c) noreturn;
extern fn pcRunIrq(top: usize, vector: usize) callconv(.c) void;
var hooks: types.TrapHooks = .{};

/// Register the dispatch table once, before secondary startup.
pub fn setHooks(value: types.TrapHooks) void {
    hooks = value;
}

/// Give each new executable an empty user FP environment and clean TLS.
pub fn initUserFrame(pc: u64, sp: u64, arg: u64) TrapFrame {
    var frame = std.mem.zeroes(TrapFrame);
    frame.pc = pc;
    frame.sp = sp;
    frame.rdi = arg;
    frame.cs = 0x23;
    frame.ss = 0x1b;
    frame.flags = 0x202;
    std.mem.writeInt(u16, frame.fp[0..2], 0x37f, .little);
    std.mem.writeInt(u32, frame.fp[24..28], 0x1f80, .little);
    return frame;
}

/// Return zero to the child, preserving the parent's stack and FS base.
pub fn cloneForkFrame(parent: *const TrapFrame) TrapFrame {
    var result = parent.*;
    result.rax = 0;
    return result;
}

/// Install a private stack and optionally replace the child's thread pointer.
pub fn cloneThreadFrame(parent: *const TrapFrame, stack: u64, tls: ?u64) TrapFrame {
    var result = cloneForkFrame(parent);
    result.sp = stack;
    result.fs = tls orelse parent.fs;
    return result;
}

/// The kernel restores the validated FS base on the next user return.
pub fn setThreadPointer(frame: *TrapFrame, value: u64) void {
    frame.fs = value;
}

/// Retrieve the interrupted user's FS base without exposing kernel GS.
pub fn threadPointer(frame: *const TrapFrame) u64 {
    return frame.fs;
}

/// Read the syscall number before replacing RAX.
pub fn syscallNumber(frame: *const TrapFrame) u64 {
    return frame.rax;
}

/// SYSCALL overwrites RCX with the return PC, so R10 holds argument four.
pub fn syscallArgs(frame: *const TrapFrame) [6]u64 {
    return .{ frame.rdi, frame.rsi, frame.rdx, frame.r10, frame.r8, frame.r9 };
}

/// Keep the number for SA_RESTART in the unused synthetic error slot.
pub fn setSyscallResult(frame: *TrapFrame, result: i64) void {
    frame.err = frame.rax;
    frame.rax = @bitCast(result);
}

/// The saved RCX already points past SYSCALL.
pub fn advanceSyscallPc(_: *TrapFrame) void {}

/// Complete any pending signals before the first ring-three return.
pub fn returnToUser(frame: *TrapFrame, top: usize) noreturn {
    cpu.disableIrq();
    if (hooks.on_user_return) |cb| cb(frame);
    pcReturnToUser(frame, top);
}

fn pcDispatchIrq(vector: usize) callconv(.c) void {
    switch (vector) {
        apic.timer => {
            apic.complete();
            if (hooks.on_timer_irq) |cb| cb();
        },
        apic.ipi => {
            apic.complete();
            if (hooks.on_software_ipi) |cb| cb();
        },
        apic.spurious => {},
        apic.external_base + 1...apic.timer - 1 => {
            cpu.postSource(@intCast(vector - apic.external_base));
            if (hooks.on_external_irq) |cb| cb();
            apic.complete();
        },
        else => {
            apic.complete();
            if (hooks.on_unhandled_irq) |cb| cb(vector, 0);
        },
    }
}

fn classify(vector: u64, err: u64) types.TrapKind {
    return switch (vector) {
        3 => .breakpoint,
        6 => .illegal_instruction,
        14 => if (err & 16 != 0) .page_fault_exec else if (err & 2 != 0) .page_fault_write else .page_fault_read,
        else => .other_exception,
    };
}

fn pcTrapDispatch(frame: *TrapFrame) callconv(.c) void {
    const user = frame.cs & 3 == 3;
    if (user) {
        if (hooks.on_user_trap) |cb| cb();
    }
    defer if (user) {
        if (hooks.on_user_return) |cb| cb(frame);
    };
    if (frame.vector == 256 and user) {
        const dispatch = hooks.on_syscall orelse fatal(frame);
        dispatch(frame);
    } else if (frame.vector >= 32 and frame.vector < 256) {
        if (hooks.irq_stack_top) |top| pcRunIrq(top(), frame.vector) else pcDispatchIrq(frame.vector);
    } else {
        const report = hooks.on_exception orelse fatal(frame);
        if (!report(.{
            .kind = classify(frame.vector, frame.err),
            .raw_cause = frame.vector,
            .fault_addr = if (frame.vector == 14) frame.cr2 else frame.pc,
            .instruction_ptr = frame.pc,
            .from_user = user,
        }, frame)) fatal(frame);
    }
    if (hooks.on_irq_exit) |cb| cb();
}

noinline fn fatal(frame: *const TrapFrame) noreturn {
    var buf: [272]u8 = undefined;
    @panic(std.fmt.bufPrint(&buf, "Unhandled x86 exception {d} error={x} CR2={x} RIP={x} RSP={x} BP={x} CS={x}", .{
        frame.vector, frame.err, frame.cr2, frame.pc, frame.sp, frame.rbp, frame.cs,
    }) catch "unhandled x86 exception");
}

test "long-mode faults distinguish instruction fetch and writes" {
    try std.testing.expectEqual(types.TrapKind.page_fault_read, classify(14, 4));
    try std.testing.expectEqual(types.TrapKind.page_fault_write, classify(14, 7));
    try std.testing.expectEqual(types.TrapKind.page_fault_exec, classify(14, 21));
    try std.testing.expectEqual(types.TrapKind.breakpoint, classify(3, 0));
}
