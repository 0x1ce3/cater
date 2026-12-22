//! Layer 0 EL1 exceptions. The BSP installs hooks once before starting APs.
//! Synchronous faults and syscall exit may schedule on the thread stack.
//! Only the masked hardware handler borrows the per-CPU IRQ stack.

const std = @import("std");
const types = @import("../../trap.zig");
const Cpu = @import("mod.zig").Cpu;

/// Linux signal frame import and export.
pub const Signal = @import("signal.zig");

/// Assembly layout shared with the exception vectors and first EL0 entry.
pub const TrapFrame = extern struct {
    x: [31]u64,
    sp: u64,
    pc: u64,
    state: u64,
    syndrome: u64,
    fault: u64,
    tls: u64,
    fpcr: u64,
    fpsr: u64,
    reserved: u64,
    simd: [32][2]u64,
};

comptime {
    if (!@import("builtin").is_test) {
        @export(&armTrapDispatch, .{ .name = "armTrapDispatch" });
        @export(&armDispatchIrq, .{ .name = "armDispatchIrq" });
    }
    std.debug.assert(@offsetOf(TrapFrame, "sp") == 248);
    std.debug.assert(@offsetOf(TrapFrame, "state") == 264);
    std.debug.assert(@offsetOf(TrapFrame, "syndrome") == 272);
    std.debug.assert(@offsetOf(TrapFrame, "tls") == 288);
    std.debug.assert(@offsetOf(TrapFrame, "simd") == 320);
    std.debug.assert(@sizeOf(TrapFrame) == 832);
}

extern fn armVectors() callconv(.c) void;
extern fn armRunIrq(top: usize) callconv(.c) void;
extern fn armReturnToUser(frame: *const TrapFrame, top: usize) callconv(.c) noreturn;
var hooks: types.TrapHooks = .{};

/// Install vectors, permit EL0 FP/SIMD and block privileged access to user pages.
pub fn init() void {
    asm volatile ("msr vbar_el1, %[v]\n msr cpacr_el1, %[fp]\n isb"
        :
        : [v] "r" (@intFromPtr(&armVectors)),
          [fp] "r" (@as(u64, 3 << 20)),
        : .{ .memory = true });
    const features = asm volatile ("mrs %[v], id_aa64mmfr1_el1"
        : [v] "=r" (-> u64),
    );
    if ((features >> 20) & 15 == 0) @panic("AArch64 requires privileged access never");
    // Clear SPAN so each exception from EL0 enters with PAN set.
    const ctl = asm volatile ("mrs %[v], sctlr_el1"
        : [v] "=r" (-> u64),
    );
    asm volatile ("msr sctlr_el1, %[v]\n isb\n .inst 0xd500419f"
        :
        : [v] "r" (ctl & ~@as(u64, 1 << 23)),
        : .{ .memory = true });
}

/// Register upward callbacks while all IRQs are still masked.
pub fn setHooks(value: types.TrapHooks) void {
    hooks = value;
}

/// Start with EL0t, IRQs unmasked, and no inherited TLS or vector state.
pub fn initUserFrame(pc: u64, sp: u64, arg: u64) TrapFrame {
    var frame = std.mem.zeroes(TrapFrame);
    frame.pc = pc;
    frame.sp = sp;
    frame.x[0] = arg;
    return frame;
}

/// Resume the child after SVC with a zero return value.
pub fn cloneForkFrame(parent: *const TrapFrame) TrapFrame {
    var child = parent.*;
    child.x[0] = 0;
    return child;
}

/// Change only the child's stack and optional TLS binding.
pub fn cloneThreadFrame(parent: *const TrapFrame, stack: u64, tls: ?u64) TrapFrame {
    var child = cloneForkFrame(parent);
    child.sp = stack;
    child.tls = tls orelse parent.tls;
    return child;
}

/// Read the AArch64 Linux syscall number in x8.
pub fn syscallNumber(frame: *const TrapFrame) u64 {
    return frame.x[8];
}

/// Collect the six possible integer arguments.
pub fn syscallArgs(frame: *const TrapFrame) [6]u64 {
    return frame.x[0..6].*;
}

/// Store the signed result in x0.
pub fn setSyscallResult(frame: *TrapFrame, result: i64) void {
    frame.x[0] = @bitCast(result);
}

/// ELR_EL1 already names the instruction following SVC.
pub fn advanceSyscallPc(_: *TrapFrame) void {}

/// Complete deferred user work and enter the new thread with a clean stack.
pub fn returnToUser(frame: *TrapFrame, top: usize) noreturn {
    Cpu.disableIrq();
    if (hooks.on_user_return) |cb| cb(frame);
    armReturnToUser(frame, top);
}

/// The GIC driver demultiplexes SGIs, timer PPIs and device SPIs.
fn armDispatchIrq() callconv(.c) void {
    if (hooks.on_external_irq) |cb| cb();
}

fn classify(esr: u64) types.TrapKind {
    return switch ((esr >> 26) & 63) {
        0 => .illegal_instruction,
        0x15 => .syscall,
        0x20, 0x21 => .page_fault_exec,
        0x24, 0x25 => if (esr & 64 != 0) .page_fault_write else .page_fault_read,
        0x3c => .breakpoint,
        else => .other_exception,
    };
}

/// Preserve the interrupted thread frame across nested IRQs and preemption.
fn armTrapDispatch(frame: *TrapFrame, vector: usize) callconv(.c) void {
    const user = frame.state & 15 == 0;
    if (user) {
        if (hooks.on_user_trap) |cb| cb();
    }
    defer if (user) {
        if (hooks.on_user_return) |cb| cb(frame);
    };
    if (vector == 1) {
        if (hooks.irq_stack_top) |top| armRunIrq(top()) else armDispatchIrq();
    } else {
        const kind = classify(frame.syndrome);
        if (vector != 0) unhandled(frame, kind);
        if (user and kind == .syscall) {
            const syscall = hooks.on_syscall orelse unhandled(frame, kind);
            syscall(frame);
        } else {
            const report = hooks.on_exception orelse unhandled(frame, kind);
            if (!report(.{
                .kind = kind,
                .raw_cause = frame.syndrome,
                .fault_addr = frame.fault,
                .instruction_ptr = frame.pc,
                .from_user = user,
            }, frame)) unhandled(frame, kind);
        }
    }
    if (hooks.on_irq_exit) |cb| cb();
}

noinline fn unhandled(frame: *const TrapFrame, kind: types.TrapKind) noreturn {
    var buf: [320]u8 = undefined;
    @panic(std.fmt.bufPrint(&buf, "Unhandled AArch64 {s} ESR={x} FAR={x} PC={x} PSTATE={x} LR={x} FP={x}", .{
        @tagName(kind), frame.syndrome, frame.fault, frame.pc, frame.state, frame.x[30], frame.x[29],
    }) catch "unhandled AArch64 exception");
}

test "EL0 syndrome decoding distinguishes abort direction and SVC" {
    const t = std.testing;
    try t.expectEqual(types.TrapKind.page_fault_exec, classify(0x80000004));
    try t.expectEqual(types.TrapKind.page_fault_read, classify(0x90000004));
    try t.expectEqual(types.TrapKind.page_fault_write, classify(0x90000044));
    try t.expectEqual(types.TrapKind.syscall, classify(0x56000000));
    try t.expectEqual(types.TrapKind.breakpoint, classify(0xf2000000));
}
