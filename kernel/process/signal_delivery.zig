//! Layer 3 process signals and user-mode return. The lifecycle lock protects
//! signal state and process identity. Only the current user thread touches
//! its saved context. No user copy, release or page fault holds the lock.

const std = @import("std");
const abi = @import("cater_abi").posix;
const hal = @import("../hal/hal.zig");
const io_wait = @import("../core/sync/io_wait.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const time = @import("../core/time.zig");
const proc = @import("table.zig");
const accounting = @import("usage.zig");
const children = @import("child_wait.zig");
const signals = @import("signals.zig");
const Process = proc.Process;
const Signal = hal.Trap.Signal;
const bit = abi.signalBit;
const lock = proc.lifecycleLock;

/// Select exactly one recipient per unblocked process-directed signal.
/// Thread-directed queues remain attached to their original TID.
pub fn refreshLocked(p: *Process) void {
    var remaining = p.signals.queue.available();
    var node = p.tasks.first;
    var wake = false;
    while (node) |n| : (node = n.next) {
        const task = proc.Task.fromNode(n);
        if (task.exiting) continue;
        const ready = p.leavingLocked(task) or p.signals.stopped or task.signals.select(&remaining);
        const flag = &task.thread.io_interrupted;
        flag.store(ready, .release);
        if (ready) {
            io_wait.notify(flag);
            wake = true;
        }
    }
    if (wake) {
        _ = p.child_exit_wq.wakeAll();
        io_wait.notifyEvents(&p.signals, 0);
    }
}

fn postLocked(p: *Process, target: ?*proc.Task, event: signals.Event) error{WouldBlock}!void {
    const sig = event.sig;
    const flag = bit(sig);
    p.signals.cancelOpposite(sig);
    var blocked = true;
    var node = p.tasks.first;
    while (node) |n| : (node = n.next) {
        const task = proc.Task.fromNode(n);
        if (task.exiting) continue;
        if (sig == abi.SIGCONT or sig == abi.SIGKILL) task.signals.queue.cancelStandard(signals.stop_mask);
        if (flag & signals.stop_mask != 0) task.signals.queue.cancelStandard(bit(abi.SIGCONT));
        if ((target == null or target == task) and task.signals.mask & flag == 0) blocked = false;
    }
    if (!p.signals.ignores(sig) or blocked) {
        const queue = if (target) |task| &task.signals.queue else &p.signals.queue;
        if (sig >= abi.SIGRTMIN and event.code != abi.SI_TIMER) try proc.checkPendingLocked(p);
        try queue.post(event);
        // A timed waiter can collect a blocked signal synchronously.
        io_wait.notifyEvents(&p.signals, abi.POLLIN);
    }
    refreshLocked(p);
}

/// Publish a waitable state transition independently of handler disposition.
pub fn childChangedLocked(parent: *Process, child: *Process, code: i32, status: i32) void {
    _ = parent.child_exit_wq.wakeAll();
    const action = parent.signals.actions[abi.SIGCHLD - 1];
    if (code >= 5 and action.flags & abi.SA_NOCLDSTOP != 0) return;
    const child_cpu = accounting.ownLocked(child).cpu;
    postLocked(parent, null, .{
        .sig = abi.SIGCHLD,
        .child_user = abi.usage.ticks(child_cpu.user_us),
        .child_system = abi.usage.ticks(child_cpu.system_us),
        .sender = child.pid,
        .code = code,
        .value = @intCast(status),
    }) catch unreachable;
}

const SendError = error{ NoProcess, WouldBlock, PermissionDenied };

/// Deliver to every selected process under one membership snapshot. A
/// successful target suffices even if another queue was full or protected.
pub fn send(caller: *Process, pid: i32, event: signals.Event) SendError!void {
    const requested = try children.Selector.signed(pid);
    const guard = lock().lock();
    defer lock().unlock(guard);
    const selector = requested.resolve(caller.membership.pgid);
    if (selector == .process) {
        const id = selector.process;
        const target = proc.findLocked(id) orelse if (proc.findTaskLocked(id)) |task| task.process else return error.NoProcess;
        return sendLocked(target, null, event);
    }
    var delivered = false;
    var failure: SendError = error.NoProcess;
    for (proc.tableLocked()) |entry| {
        const target = entry orelse continue;
        if (target.state == .detached) continue;
        if (selector == .all and (target.pid == 1 or target == caller)) continue;
        if (!selector.matches(target.pid, target.membership.pgid)) continue;
        sendLocked(target, null, event) catch |err| {
            failure = err;
            continue;
        };
        delivered = true;
    }
    if (!delivered) return failure;
}

/// Post a kernel-generated job control signal to all running members.
/// The caller holds the lifecycle lock throughout the group transition.
pub fn groupLocked(pgid: u32, sig: u32) void {
    std.debug.assert(sig > 0 and sig < abi.SIGRTMIN);
    for (proc.tableLocked()) |entry| {
        const target = entry orelse continue;
        if (target.state != .running or target.membership.pgid != pgid) continue;
        sendLocked(target, null, .{ .sig = sig, .code = 128 }) catch continue;
    }
}

/// Address a live thread, optionally checking group membership for tgkill.
pub fn sendThread(pid: ?u32, tid: u32, event: signals.Event) SendError!void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const task = proc.findTaskLocked(tid) orelse return error.NoProcess;
    if (pid != null and task.process.pid != pid.?) return error.NoProcess;
    try sendLocked(task.process, task, event);
}

/// Publish a validated timer expiration under the lifecycle lock. Preserve
/// a full real-time queue so the caller can retry the original deadline.
pub fn timerLocked(p: *Process, target: ?*proc.Task, event: signals.Event) error{WouldBlock}!void {
    sendLocked(p, target, event) catch |err| switch (err) {
        error.WouldBlock => return error.WouldBlock,
        error.NoProcess, error.PermissionDenied => {},
    };
}

fn sendLocked(target: *Process, task: ?*proc.Task, event: signals.Event) SendError!void {
    if (event.sig == 0 or target.state == .zombie) return;
    if (target.pid == 1 and target.signals.actions[event.sig - 1].handler == abi.SIG_DFL and
        !signals.defaultIgnored(event.sig)) return error.PermissionDenied;
    const stopped = target.signals.stopped;
    try postLocked(target, task, event);
    if (stopped and !target.signals.stopped) {
        _ = target.child_exit_wq.wakeAll();
        if (event.sig == abi.SIGCONT) {
            target.child_event = 0xffff;
            if (proc.findLocked(target.ppid)) |parent| childChangedLocked(parent, target, abi.CLD_CONTINUED, abi.SIGCONT);
        }
    }
}

/// Return a snapshot for rt_sigpending. The kernel set is one machine word.
pub fn pending(p: *Process) u64 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const local = &proc.currentTask().signals;
    return (p.signals.queue.available() | local.queue.available()) & local.mask;
}

/// Only the current thread changes its mask.
pub fn setMask(p: *Process, mask: u64, temporary: bool) void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const local = &proc.currentTask().signals;
    if (temporary) local.restore_mask = local.mask;
    p.signals.replaceMask(local, mask);
    refreshLocked(p);
}

/// Read an action under the same lock used by sibling updates.
pub fn getAction(p: *Process, sig: u32) abi.SigAction {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return p.signals.actions[sig - 1];
}

/// Change a disposition after all user buffers have been successfully copied.
pub fn setAction(p: *Process, sig: u32, action: abi.SigAction) void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    p.signals.setAction(sig, action);
    if (p.signals.ignores(sig)) {
        var node = p.tasks.first;
        while (node) |n| : (node = n.next) proc.Task.fromNode(n).signals.queue.discard(sig);
    }
    refreshLocked(p);
}

/// Wait for a particular set, giving matching signals priority over EINTR.
/// The maximum deadline denotes an infinite wait. No periodic scans are needed.
pub fn takeTimed(p: *Process, set: u64, deadline: u64) error{ Interrupted, WouldBlock }!signals.Event {
    while (true) {
        var keys: [1]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&p.signals);
        defer waiter.cancel();
        const guard = lock().lock();
        const eligible = set & ~abi.unmaskable;
        const event = proc.currentTask().signals.queue.take(eligible) orelse p.signals.queue.take(eligible);
        if (event) |record| {
            p.timers.delivered(record);
            refreshLocked(p);
        }
        const interrupted = scheduler.currentThread().io_interrupted.load(.acquire);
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
    const task = proc.currentTask();
    if (task.signals.mask & bit(sig) != 0 or p.signals.actions[sig - 1].handler <= abi.SIG_IGN) return false;
    const instruction = sig == abi.SIGILL or sig == abi.SIGTRAP;
    task.fault_signal = .{
        .sig = sig,
        .code = if (sig == abi.SIGBUS) 2 else 1,
        .sender = if (instruction) info.instruction_ptr else info.fault_addr,
    };
    return true;
}

/// Stop a task group while the lifecycle lock is held.
pub fn stopLocked(p: *Process, sig: u32) void {
    if (sig != abi.SIGSTOP and proc.orphanedLocked(p.membership.pgid)) {
        refreshLocked(p);
        return;
    }
    p.signals.stopped = true;
    refreshLocked(p);
    p.child_event = @intCast((sig << 8) | 0x7f);
    if (proc.findLocked(p.ppid)) |parent| childChangedLocked(parent, p, abi.CLD_STOPPED, @intCast(sig));
}

/// Preserve a timed syscall's original deadline across a default job stop.
/// Caught signals, termination and non-stop events still use normal return
/// delivery. No user memory is needed to restart the in-kernel wait.
pub fn resumeTimedWait(p: *Process) bool {
    const task = proc.currentTask();
    const local = &task.signals;
    while (true) {
        const guard = lock().lock();
        if (p.leavingLocked(task)) {
            lock().unlock(guard);
            return false;
        }
        if (p.signals.stopped) {
            p.child_exit_wq.sleepLocked(lock(), guard);
            continue;
        }
        defer lock().unlock(guard);
        const eligible = local.queue.available() & ~local.mask | p.signals.queue.available() & local.selected;
        if (eligible == 0) return true;
        if (eligible & ~signals.stop_mask != 0) return false;
        var bits = eligible;
        while (bits != 0) : (bits &= bits - 1) {
            if (p.signals.actions[@ctz(bits)].handler != abi.SIG_DFL) return false;
        }
        const event = p.signals.next(local) orelse return true;
        p.timers.delivered(event);
        stopLocked(p, event.sig);
    }
}
