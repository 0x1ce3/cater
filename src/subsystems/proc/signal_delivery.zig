//! Layer 3 process signals and user-mode return. The lifecycle lock protects
//! signal state and process identity. Only the current user thread touches
//! its saved context. No user copy, release or page fault holds the lock.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const hal = @import("../../hal/hal.zig");
const io_wait = @import("../../ke/sync/io_wait.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const time = @import("../../ke/time.zig");
const usercopy = @import("../../mm/usercopy.zig");
const mm = @import("../../mm/address_space.zig");
const proc = @import("process.zig");
const signals = @import("signals.zig");
const Process = proc.Process;
const Signal = hal.Trap.Signal;
const bit = abi.signalBit;
const lock = proc.lifecycleLock;

/// Publish the current interrupt predicate before traversing registrations.
/// A matching signal may also wake a thread asleep inside wait4.
pub fn refreshLocked(p: *Process) void {
    const thread = p.main_thread orelse return;
    const ready = p.signals.ready() != 0;
    thread.io_interrupted.store(ready, .release);
    if (ready) {
        io_wait.notify(&thread.io_interrupted);
        _ = p.child_exit_wq.wakeAll();
    }
}

fn postLocked(p: *Process, event: signals.Event) error{WouldBlock}!void {
    try p.signals.post(event);
    refreshLocked(p);
    // A timed signal waiter can consume a blocked signal.
    if (p.signals.pending & bit(event.sig) != 0) io_wait.notify(&p.signals);
}

/// Publish a waitable state transition independently of handler disposition.
pub fn childChangedLocked(parent: *Process, child: *Process, code: i32, status: i32) void {
    _ = parent.child_exit_wq.wakeAll();
    const action = parent.signals.actions[abi.SIGCHLD - 1];
    if (code >= 5 and action.flags & abi.SA_NOCLDSTOP != 0) return;
    postLocked(parent, .{
        .sig = abi.SIGCHLD,
        .sender = child.pid,
        .code = code,
        .value = @intCast(status),
    }) catch unreachable;
}

/// Signal zero performs only the PID check. PID 1 must remain available
/// to adopt orphan processes, including while the shell is restarting.
pub fn send(pid: u32, event: signals.Event) error{ NoProcess, WouldBlock, PermissionDenied }!void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const target = proc.findLocked(pid) orelse return error.NoProcess;
    if (event.sig == 0 or target.state == .zombie) return;
    if (pid == 1 and target.signals.actions[event.sig - 1].handler == abi.SIG_DFL and
        !signals.defaultIgnored(event.sig)) return error.PermissionDenied;
    const stopped = target.signals.stopped;
    try postLocked(target, event);
    if (stopped and !target.signals.stopped) {
        _ = target.child_exit_wq.wakeAll();
        if (event.sig == abi.SIGCONT) {
            target.child_event = 0xffff;
            if (proc.findLocked(target.ppid)) |parent| childChangedLocked(parent, target, 6, abi.SIGCONT);
        }
    }
}

/// Return a snapshot for rt_sigpending. The kernel set is one machine word.
pub fn pending(p: *Process) u64 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return p.signals.pending & p.signals.mask;
}

/// Only the current thread changes its mask.
pub fn setMask(p: *Process, mask: u64, temporary: bool) void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (temporary) p.signals.restore_mask = p.signals.mask;
    p.signals.mask = mask & ~abi.unmaskable;
    refreshLocked(p);
}

/// Change a disposition after all user buffers have been successfully copied.
pub fn setAction(p: *Process, sig: u32, action: abi.SigAction) void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    p.signals.setAction(sig, action);
    refreshLocked(p);
}

/// Wait for a particular set, giving matching signals priority over EINTR.
/// A null deadline denotes an infinite wait. No periodic scans are needed.
pub fn takeTimed(p: *Process, set: u64, deadline: u64) error{ Interrupted, WouldBlock }!signals.Event {
    while (true) {
        var keys: [1]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&p.signals);
        defer waiter.cancel();
        const guard = lock().lock();
        const event = p.signals.take(set & ~abi.unmaskable);
        if (event != null) refreshLocked(p);
        const interrupted = p.signals.ready() != 0;
        lock().unlock(guard);
        if (event) |e| return e;
        if (interrupted) return error.Interrupted;
        if (time.uptimeUs() >= deadline) return error.WouldBlock;
        waiter.wait(deadline);
    }
}

/// A synchronous exception takes priority over ordinary pending signals.
/// A blocked or uncaught fault must not loop forever at the same PC.
pub fn queueFault(p: *Process, sig: u32, info: hal.trap_types.TrapInfo) bool {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (p.signals.mask & bit(sig) != 0 or p.signals.actions[sig - 1].handler <= abi.SIG_IGN) return false;
    const instruction = sig == abi.SIGILL or sig == abi.SIGTRAP;
    p.fault_signal = .{
        .sig = sig,
        .code = if (sig == abi.SIGBUS) 2 else 1,
        .sender = if (instruction) info.instruction_ptr else info.fault_addr,
    };
    return true;
}

/// Called with interrupts masked, including the initial entry after fork.
/// In the common case there is no need to acquire the global lifecycle lock.
pub fn onUserReturn(raw: *anyopaque) void {
    const thread = scheduler.currentThread();
    const p = proc.current() orelse return;
    if (!thread.io_interrupted.load(.acquire) and p.fault_signal == null and
        p.signals.restore_mask == null and p.restart_arg == null) return;
    const tf: *hal.Trap.TrapFrame = @ptrCast(@alignCast(raw));
    hal.Cpu.enableIrq();
    defer hal.Cpu.disableIrq();
    deliver(p, tf);
}

fn deliver(p: *Process, tf: *hal.Trap.TrapFrame) void {
    const state = &p.signals;
    const restart_arg = p.restart_arg;
    p.restart_arg = null;
    while (true) {
        const guard = lock().lock();
        if (state.stopped) {
            p.child_exit_wq.sleepLocked(lock(), guard);
            continue;
        }
        const event = p.fault_signal orelse state.take(state.ready()) orelse {
            if (state.restore_mask) |mask| {
                state.mask = mask;
                state.restore_mask = null;
                lock().unlock(guard);
                continue;
            }
            refreshLocked(p);
            lock().unlock(guard);
            if (restart_arg) |arg| Signal.restart(tf, arg);
            return;
        };
        p.fault_signal = null;
        const sig = event.sig;
        const action = state.actions[sig - 1];
        if (state.ignores(sig)) {
            lock().unlock(guard);
            continue;
        }
        if (action.handler == abi.SIG_DFL) {
            if (bit(sig) & signals.stop_mask != 0) {
                state.stopped = true;
                p.child_event = @intCast((sig << 8) | 0x7f);
                if (proc.findLocked(p.ppid)) |parent| childChangedLocked(parent, p, 5, @intCast(sig));
                lock().unlock(guard);
                continue;
            }
            lock().unlock(guard);
            proc.exitCurrentSignal(@intCast(sig));
        }
        const saved = state.enter(sig, action);
        refreshLocked(p);
        lock().unlock(guard);
        if (action.flags & abi.SA_RESTART != 0) {
            if (restart_arg) |arg| Signal.restart(tf, arg);
        }
        installFrame(p, tf, event, action, saved) catch proc.exitCurrentSignal(abi.SIGSEGV);
        return;
    }
}

/// Snapshot the installed stack with SS_ONSTACK derived from the current SP.
pub fn stackAt(p: *Process, tf: *const hal.Trap.TrapFrame) abi.SigStack {
    var stack = p.signals.stack;
    if (stack.contains(Signal.stackPointer(tf))) stack.flags = abi.SS_ONSTACK;
    return stack;
}

/// Normalize a stack supplied by sigaltstack or a saved context.
pub fn validateStack(stack: abi.SigStack) error{ InvalidArgument, OutOfMemory }!abi.SigStack {
    if (stack.flags == abi.SS_DISABLE) return .{};
    if (stack.flags != 0 and stack.flags != abi.SS_ONSTACK) return error.InvalidArgument;
    if (stack.size < 2048) return error.OutOfMemory;
    if (stack.sp < mm.user_va_min or stack.size > mm.user_va_max -| stack.sp) return error.InvalidArgument;
    return .{ .sp = stack.sp, .flags = 0, .size = stack.size };
}

noinline fn installFrame(p: *Process, tf: *hal.Trap.TrapFrame, event: signals.Event, action: abi.SigAction, mask: u64) !void {
    try p.address_space.fault(action.handler, false, true);
    const stack = stackAt(p, tf);
    const use_alt = action.flags & abi.SA_ONSTACK != 0 and stack.flags == 0;
    const top = if (use_alt) stack.sp + stack.size else Signal.stackPointer(tf);
    const sp = std.mem.alignBackward(u64, top -| @sizeOf(Signal.Frame), 16);
    if ((use_alt or stack.flags == abi.SS_ONSTACK) and sp < stack.sp) return error.InvalidStack;
    var frame: Signal.Frame = undefined;
    Signal.save(tf, &frame, event.info(), mask, stack);
    try usercopy.writeUserValue(Signal.Frame, p.address_space, sp, &frame);
    Signal.enter(tf, sp, action.handler, @import("elf_loader.zig").signal_trampoline, event.sig);
}

/// A malformed or inaccessible frame kills only the returning user process.
pub noinline fn restore(p: *Process, tf: *hal.Trap.TrapFrame) void {
    const sp = Signal.stackPointer(tf);
    if (sp & 15 != 0) proc.exitCurrentSignal(abi.SIGSEGV);
    var frame: Signal.Frame = undefined;
    usercopy.copyFromUser(p.address_space, std.mem.asBytes(&frame), sp) catch proc.exitCurrentSignal(abi.SIGSEGV);
    const stack = validateStack(frame.stack) catch proc.exitCurrentSignal(abi.SIGSEGV);
    if (!Signal.restore(tf, &frame, mm.user_va_min, mm.user_va_max)) proc.exitCurrentSignal(abi.SIGSEGV);
    p.signals.stack = stack;
    setMask(p, frame.mask, false);
}
