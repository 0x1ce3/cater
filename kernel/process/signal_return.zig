//! Layer 3 signal frame installation and user return. Dequeue under the
//! lifecycle lock and copy to userspace only after releasing it.

const std = @import("std");
const abi = @import("cater_abi").posix;
const hal = @import("../hal/hal.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const usercopy = @import("../memory/usercopy.zig");
const mm = @import("../memory/address_space.zig");
const proc = @import("process.zig");
const signals = @import("signals.zig");
const Process = proc.Process;
const Signal = hal.Trap.Signal;
const bit = abi.signalBit;
const lock = proc.lifecycleLock;

/// Called with interrupts masked, including the initial entry after fork.
/// In the common case there is no need to acquire the global lifecycle lock.
pub fn onUserReturn(raw: *anyopaque) void {
    const thread = scheduler.currentThread();
    const p = proc.current() orelse return;
    const task = proc.currentTask();
    if (!thread.io_interrupted.load(.acquire) and task.fault_signal == null and
        task.signals.restore_mask == null and task.restart_arg == null) return;
    const tf: *hal.Trap.TrapFrame = @ptrCast(@alignCast(raw));
    hal.Cpu.enableIrq();
    defer hal.Cpu.disableIrq();
    deliver(p, tf);
}

fn deliver(p: *Process, tf: *hal.Trap.TrapFrame) void {
    const state = &p.signals;
    const task = proc.currentTask();
    const local = &task.signals;
    const restart_arg = task.restart_arg;
    task.restart_arg = null;
    while (true) {
        const guard = lock().lock();
        if (p.leavingLocked(task)) {
            lock().unlock(guard);
            proc.exitThread(0);
        }
        if (state.stopped) {
            p.child_exit_wq.sleepLocked(lock(), guard);
            continue;
        }
        const event = task.fault_signal orelse state.next(local) orelse {
            if (local.restore_mask) |mask| {
                state.replaceMask(local, mask);
                local.restore_mask = null;
                proc.signal.refreshLocked(p);
                lock().unlock(guard);
                continue;
            }
            proc.signal.refreshLocked(p);
            lock().unlock(guard);
            if (restart_arg) |arg| Signal.restart(tf, arg);
            return;
        };
        task.fault_signal = null;
        p.timers.delivered(event);
        const sig = event.sig;
        const action = state.actions[sig - 1];
        if (state.ignores(sig)) {
            proc.signal.refreshLocked(p);
            lock().unlock(guard);
            continue;
        }
        if (action.handler == abi.SIG_DFL) {
            if (bit(sig) & signals.stop_mask != 0) {
                proc.signal.stopLocked(p, sig);
                lock().unlock(guard);
                continue;
            }
            lock().unlock(guard);
            proc.exitCurrentSignal(@intCast(sig));
        }
        const saved = state.enter(local, sig, action);
        proc.signal.refreshLocked(p);
        lock().unlock(guard);
        if (action.flags & abi.SA_RESTART != 0) {
            if (restart_arg) |arg| Signal.restart(tf, arg);
        }
        installFrame(p, tf, event, action, saved) catch proc.exitCurrentSignal(abi.SIGSEGV);
        return;
    }
}

/// Snapshot the installed stack with SS_ONSTACK derived from the current SP.
pub fn stackAt(_: *Process, tf: *const hal.Trap.TrapFrame) abi.SigStack {
    var stack = proc.currentTask().signals.stack;
    if (stack.contains(Signal.stackPointer(tf))) stack.flags = abi.SS_ONSTACK;
    return stack;
}

/// Normalize a stack supplied by sigaltstack or a saved context.
pub fn validateStack(stack: abi.SigStack) error{ InvalidArgument, OutOfMemory }!abi.SigStack {
    if (stack.flags == abi.SS_DISABLE) return .{};
    if (stack.flags != 0 and stack.flags != abi.SS_ONSTACK) return error.InvalidArgument;
    if (stack.size < abi.min_signal_stack) return error.OutOfMemory;
    if (stack.sp < mm.user_va_min or stack.size > mm.user_va_max -| stack.sp) return error.InvalidArgument;
    return .{ .sp = stack.sp, .flags = 0, .size = stack.size };
}

noinline fn installFrame(p: *Process, tf: *hal.Trap.TrapFrame, event: signals.Event, action: abi.SigAction, mask: u64) !void {
    try p.image.space.fault(action.handler, false, true);
    const stack = stackAt(p, tf);
    const use_alt = action.flags & abi.SA_ONSTACK != 0 and stack.flags == 0;
    const top = if (use_alt) stack.sp + stack.size else Signal.stackPointer(tf) -| hal.signal_red_zone;
    const sp = std.mem.alignBackward(u64, top -| @sizeOf(Signal.Frame), 16);
    if ((use_alt or stack.flags == abi.SS_ONSTACK) and sp < stack.sp) return error.InvalidStack;
    var frame: Signal.Frame = undefined;
    Signal.save(tf, &frame, event.info(), mask, stack);
    const restorer = action.trampoline(@import("elf_loader.zig").signal_trampoline);
    hal.prepareSignalFrame(&frame, sp, restorer);
    try usercopy.writeUserValue(Signal.Frame, p.image.space, sp, &frame);
    Signal.enter(tf, sp, action.handler, restorer, event.sig);
}

/// A malformed or inaccessible frame kills only the returning user process.
pub noinline fn restore(p: *Process, tf: *hal.Trap.TrapFrame) void {
    const sp = hal.signalFrameAddress(tf);
    if (sp & 15 != 0) proc.exitCurrentSignal(abi.SIGSEGV);
    var frame: Signal.Frame = undefined;
    usercopy.copyFromUser(p.image.space, std.mem.asBytes(&frame), sp) catch proc.exitCurrentSignal(abi.SIGSEGV);
    const stack = validateStack(frame.stack) catch proc.exitCurrentSignal(abi.SIGSEGV);
    if (!Signal.restore(tf, &frame, mm.user_va_min, mm.user_va_max)) proc.exitCurrentSignal(abi.SIGSEGV);
    proc.currentTask().signals.stack = stack;
    proc.signal.setMask(p, frame.mask, false);
}
