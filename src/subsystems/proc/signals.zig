//! Layer 3 Linux signal state. The process table lock serializes producers,
//! dequeue, mask changes and disposition updates. No allocation or usercopy
//! occurs while signals are posted, including child status notifications.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const bit = abi.signalBit;

/// A kernel-generated record. Only ABI fields meaningful for its origin
/// survive delivery, so padding cannot disclose kernel memory.
pub const Event = struct {
    sig: u32,
    code: i32 = 0,
    sender: u64 = 0,
    value: u64 = 0,
    child_user: i64 = 0,
    child_system: i64 = 0,

    /// SI_TIMER reuses the sender union for two 32-bit integers.
    pub fn timer(sig: u32, id: u32, value: u64, overrun: u64) Event {
        var event = Event{ .sig = sig, .code = abi.SI_TIMER, .sender = id, .value = value };
        event.addOverrun(overrun);
        return event;
    }

    fn addOverrun(self: *Event, count: u64) void {
        const total: u64 = @min(std.math.maxInt(i32), (self.sender >> 32) +| count);
        self.sender = (self.sender & 0xffff_ffff) | (total << 32);
    }

    fn fromTimer(self: Event, id: u32) bool {
        return self.code == abi.SI_TIMER and @as(u32, @truncate(self.sender)) == id;
    }

    /// Convert queued values and child status without exposing unused bytes.
    pub fn descriptor(self: Event) abi.SignalFdInfo {
        var record = abi.SignalFdInfo{ .signo = self.sig, .code = self.code, .pid = @truncate(self.sender) };
        if (self.code == abi.SI_TIMER) {
            record.pid = 0;
            record.tid = @truncate(self.sender);
            record.overrun = @truncate(self.sender >> 32);
        }
        if (self.code == -1 or self.code == abi.SI_TIMER) {
            record.int = @bitCast(@as(u32, @truncate(self.value)));
            record.ptr = self.value;
        } else if (self.sig == abi.SIGCHLD and self.code > 0) {
            record.status = @bitCast(@as(u32, @truncate(self.value)));
            record.utime = @intCast(self.child_user);
            record.stime = @intCast(self.child_system);
        }
        return record;
    }

    /// Marshal a process ID, fault address or child status into siginfo_t.
    pub fn info(self: Event) abi.SigInfo {
        return .{
            .signo = @intCast(self.sig),
            .code = self.code,
            .sender = self.sender,
            .value = self.value,
            .utime = self.child_user,
            .stime = self.child_system,
        };
    }
};

/// All stop dispositions are cancelled by a continue, even when blocked.
pub const stop_mask = bit(abi.SIGSTOP) | bit(abi.SIGTSTP) | bit(abi.SIGTTIN) | bit(abi.SIGTTOU);

/// Disposition applied in the absence of an explicit handler.
pub fn defaultIgnored(sig: u32) bool {
    return switch (sig) {
        abi.SIGCHLD, abi.SIGCONT, abi.SIGWINCH, abi.SIGURG => true,
        else => false,
    };
}

/// Pending data for one thread or for the entire process. Standard signals
/// coalesce and real-time signals share a bounded FIFO within each queue.
pub const Queue = struct {
    pending: u64 = 0,
    held: u64 = 0,
    invalidated: u64 = 0,
    standard: [abi.SIGRTMIN - 1]Event = undefined,
    queued: [32]Event = undefined,
    count: usize = 0,

    /// Queued records that lack a separate POSIX timer reservation.
    pub fn charged(self: *const Queue) usize {
        var n: usize = 0;
        for (self.queued[0..self.count]) |event| {
            if (event.code != abi.SI_TIMER) n += 1;
        }
        return n;
    }

    /// Synchronous readers reserve one record per signal number. Its
    /// position stays occupied until usercopy succeeds or rolls back.
    pub fn available(self: *const Queue) u64 {
        return self.pending & ~self.held;
    }

    /// Cancel standard signals, including records held across a user copy.
    pub fn cancelStandard(self: *Queue, mask: u64) void {
        std.debug.assert(mask & ~(bit(abi.SIGRTMIN) - 1) == 0);
        self.pending &= ~mask;
        self.invalidated |= mask & self.held;
    }

    /// Hold the oldest eligible record in place without freeing FIFO space.
    pub fn reserve(self: *Queue, eligible: u64) ?Event {
        const selected = self.available() & eligible;
        if (selected == 0) return null;
        const sig = @as(u32, @ctz(selected)) + 1;
        self.held |= bit(sig);
        if (sig < abi.SIGRTMIN) return self.standard[sig - 1];
        for (self.queued[0..self.count]) |event| if (event.sig == sig) return event;
        unreachable;
    }

    /// A concurrent discard can be followed by a new post of the same
    /// number. Never consume that replacement on behalf of an old copy.
    pub fn finish(self: *Queue, sig: u32, success: bool) void {
        const flag = bit(sig);
        std.debug.assert(self.held & flag != 0);
        self.held &= ~flag;
        if (success and self.invalidated & flag == 0) {
            _ = self.take(flag) orelse unreachable;
        }
        self.invalidated &= ~flag;
    }

    /// Remove all instances after an ignore, stop or continue transition.
    pub fn discard(self: *Queue, sig: u32) void {
        self.pending &= ~bit(sig);
        self.invalidated |= bit(sig) & self.held;
        if (sig < abi.SIGRTMIN) return;
        var keep: usize = 0;
        for (self.queued[0..self.count]) |event| {
            if (event.sig == sig) continue;
            self.queued[keep] = event;
            keep += 1;
        }
        self.count = keep;
    }

    fn timerEvent(self: *Queue, sig: u32, id: u32) ?*Event {
        if (self.pending & bit(sig) == 0) return null;
        if (sig < abi.SIGRTMIN) {
            const event = &self.standard[sig - 1];
            return if (event.fromTimer(id)) event else null;
        }
        for (self.queued[0..self.count]) |*event|
            if (event.sig == sig and event.fromTimer(id)) return event;
        return null;
    }

    /// Fold subsequent expirations into a single pending notification.
    /// Leave the schedule untouched during signalfd copyout so rollback
    /// and successful delivery both account for intervening expirations.
    pub fn mergeTimer(self: *Queue, sig: u32, id: u32, count: u64) enum { absent, held, merged } {
        const event = self.timerEvent(sig, id) orelse return .absent;
        if (self.held & bit(sig) != 0) return .held;
        event.addOverrun(count);
        return .merged;
    }

    /// Drop one timer without disturbing other producers of the same signal.
    pub fn discardTimer(self: *Queue, sig: u32, id: u32) void {
        const event = self.timerEvent(sig, id) orelse return;
        const flag = bit(sig);
        if (sig < abi.SIGRTMIN) return self.cancelStandard(flag);
        var earlier = false;
        for (self.queued[0..self.count], 0..) |*current, i| {
            if (current.sig != sig) continue;
            if (current != event) {
                earlier = true;
                continue;
            }
            if (!earlier) self.invalidated |= self.held & flag;
            self.removeQueued(i);
            return;
        }
        unreachable;
    }

    fn removeQueued(self: *Queue, i: usize) void {
        const flag = bit(self.queued[i].sig);
        std.mem.copyForwards(Event, self.queued[i .. self.count - 1], self.queued[i + 1 .. self.count]);
        self.count -= 1;
        for (self.queued[0..self.count]) |remaining| {
            if (bit(remaining.sig) == flag) {
                self.pending |= flag;
                return;
            }
        }
        self.pending &= ~flag;
    }

    /// Queue one validated event after the disposition check.
    pub fn post(self: *Queue, event: Event) error{WouldBlock}!void {
        const sig = event.sig;
        const flag = bit(sig);
        if (sig < abi.SIGRTMIN) {
            if (self.pending & flag != 0) return;
            self.standard[sig - 1] = event;
        } else {
            if (self.count == self.queued.len) return error.WouldBlock;
            self.queued[self.count] = event;
            self.count += 1;
        }
        self.pending |= flag;
    }

    /// Take the oldest instance of the highest-priority eligible signal.
    pub fn take(self: *Queue, eligible: u64) ?Event {
        const selected = self.available() & eligible;
        if (selected == 0) return null;
        const sig: u32 = if (selected & bit(abi.SIGKILL) != 0) abi.SIGKILL else @as(u32, @ctz(selected)) + 1;
        self.pending &= ~bit(sig);
        if (sig < abi.SIGRTMIN) return self.standard[sig - 1];
        for (self.queued[0..self.count], 0..) |event, i| {
            if (event.sig != sig) continue;
            self.removeQueued(i);
            return event;
        }
        unreachable;
    }
};

/// Only the calling thread changes its stack or mask. The lifecycle lock
/// serializes changes that affect signal selection by other threads.
pub const Local = struct {
    queue: Queue = .{},
    mask: u64 = 0,
    stack: abi.SigStack = .{},
    restore_mask: ?u64 = null,
    selected: u64 = 0,

    /// Fork inherits the alternate stack. A VM-sharing clone starts without it.
    pub fn inherit(self: *Local, source: *const Local, fork: bool) void {
        self.mask = source.mask;
        if (fork) self.stack = source.stack;
    }

    /// Reassign each process signal to at most one eligible thread.
    pub fn select(self: *Local, remaining: *u64) bool {
        self.selected = remaining.* & ~self.mask;
        remaining.* &= ~self.selected;
        return self.selected != 0 or self.queue.available() & ~self.mask != 0;
    }
};

/// Shared dispositions, process-directed signals and group stop state.
pub const State = struct {
    actions: [abi.SIGRTMAX]abi.SigAction = @splat(.{}),
    queue: Queue = .{},
    stopped: bool = false,

    /// Fork copies handlers without copying pending events.
    pub fn inherit(self: *State, parent: *const State) void {
        self.actions = parent.actions;
    }

    /// Exec preserves ignored dispositions and pending data.
    pub fn exec(self: *State) void {
        for (&self.actions) |*action| {
            if (action.handler != abi.SIG_IGN) action.* = .{};
        }
    }

    /// Linux ignores invalid mask bits for uncatchable signals.
    pub fn setAction(self: *State, sig: u32, action: abi.SigAction) void {
        self.actions[sig - 1] = .{
            .handler = action.handler,
            .mask = action.mask & ~abi.unmaskable,
            .restorer = action.restorer,
            .flags = action.flags & (abi.SA_RESTORER | abi.SA_NOCLDSTOP | abi.SA_NOCLDWAIT | abi.SA_SIGINFO | abi.SA_ONSTACK | abi.SA_RESTART | abi.SA_NODEFER | abi.SA_RESETHAND),
        };
        if (self.ignores(sig)) self.queue.discard(sig);
    }

    /// A default child action still allows wait4 to reap the child.
    pub fn autoReap(self: *const State) bool {
        const action = self.actions[abi.SIGCHLD - 1];
        return action.handler == abi.SIG_IGN or action.flags & abi.SA_NOCLDWAIT != 0;
    }

    /// Test whether an unblocked signal calls for no user notification.
    pub fn ignores(self: *const State, sig: u32) bool {
        const action = self.actions[sig - 1];
        return action.handler == abi.SIG_IGN or (action.handler == abi.SIG_DFL and defaultIgnored(sig));
    }

    /// Discard a blocked default-ignored signal on unmask.
    pub fn replaceMask(self: *State, local: *Local, mask: u64) void {
        local.mask = mask & ~abi.unmaskable;
        var candidates = (local.queue.pending | self.queue.pending) & ~local.mask;
        while (candidates != 0) : (candidates &= candidates - 1) {
            const sig: u32 = @as(u32, @ctz(candidates)) + 1;
            if (self.ignores(sig)) {
                self.queue.discard(sig);
                local.queue.discard(sig);
            }
        }
    }

    /// Group stop and continue cancellation applies even to blocked signals.
    pub fn cancelOpposite(self: *State, sig: u32) void {
        if (sig == abi.SIGCONT or sig == abi.SIGKILL) {
            self.stopped = false;
            self.queue.cancelStandard(stop_mask);
        }
        if (bit(sig) & stop_mask != 0) self.queue.cancelStandard(bit(abi.SIGCONT));
    }

    /// Take a signal for asynchronous delivery, giving SIGKILL priority.
    pub fn next(self: *State, local: *Local) ?Event {
        if (self.queue.take(local.selected & bit(abi.SIGKILL))) |event| return event;
        return local.queue.take(~local.mask) orelse self.queue.take(local.selected);
    }

    /// Save the per-thread mask, applying one-shot actions for the process.
    pub fn enter(self: *State, local: *Local, sig: u32, action: abi.SigAction) u64 {
        const previous = local.restore_mask orelse local.mask;
        local.restore_mask = null;
        local.mask |= action.mask;
        if (action.flags & abi.SA_NODEFER == 0) local.mask |= bit(sig);
        if (action.flags & abi.SA_RESETHAND != 0) self.actions[sig - 1] = .{};
        return previous;
    }
};

test "signal read reservations survive faults and cannot consume replacements" {
    const t = std.testing;
    var q = Queue{};
    const flag = bit(abi.SIGUSR1);
    try q.post(.{ .sig = abi.SIGUSR1, .sender = 7 });
    try t.expectEqual(7, q.reserve(flag).?.sender);
    try t.expect(q.take(flag) == null and q.reserve(flag) == null);
    q.finish(abi.SIGUSR1, false);
    try t.expectEqual(7, q.reserve(flag).?.sender);
    q.discard(abi.SIGUSR1);
    try q.post(.{ .sig = abi.SIGUSR1, .sender = 12 });
    q.finish(abi.SIGUSR1, true);
    try t.expectEqual(12, q.take(flag).?.sender);
    try t.expect(q.take(flag) == null);
}

test "real-time read reservations preserve order and enforce the queue bound" {
    const t = std.testing;
    var q = Queue{};
    const rt = abi.SIGRTMIN + 4;
    for (0..q.queued.len) |i| try q.post(.{ .sig = rt, .value = i });
    try t.expectEqual(0, q.reserve(bit(rt)).?.value);
    try t.expectError(error.WouldBlock, q.post(.{ .sig = rt }));
    q.finish(rt, false);
    try t.expectEqual(0, q.reserve(bit(rt)).?.value);
    q.finish(rt, true);
    try q.post(.{ .sig = rt, .value = 41 });
    try t.expectEqual(1, q.reserve(bit(rt)).?.value);
    q.discard(rt);
    try q.post(.{ .sig = rt, .value = 42 });
    q.finish(rt, true);
    try t.expectEqual(42, q.take(bit(rt)).?.value);
    try t.expectEqual(0, q.count);
}

test "signalfd reports queued data separately from child status" {
    const t = std.testing;
    const data = (Event{ .sig = abi.SIGCHLD, .code = -1, .sender = 8, .value = 0x11223344ffffffff }).descriptor();
    try t.expectEqual(8, data.pid);
    try t.expectEqual(-1, data.int);
    try t.expectEqual(0x11223344ffffffff, data.ptr);
    try t.expectEqual(0, data.status);
    const status = (Event{ .sig = abi.SIGCHLD, .code = 1, .sender = 9, .value = 13 }).descriptor();
    try t.expectEqual(13, status.status);
    try t.expectEqual(0, status.ptr);
    try t.expectEqual(0, status.int);
}

test "standard signals coalesce and real-time signals preserve sender order" {
    const t = std.testing;
    var s: Queue = .{};
    const mask = bit(abi.SIGUSR1);
    try s.post(.{ .sig = abi.SIGUSR1, .sender = 12 });
    try s.post(.{ .sig = abi.SIGUSR1, .sender = 13 });
    try s.post(.{ .sig = 64, .value = 9 });
    try s.post(.{ .sig = 35, .value = 42 });
    try s.post(.{ .sig = 35, .value = 43 });
    try t.expectEqual(42, s.take(s.pending & ~mask).?.value);
    try t.expectEqual(43, s.take(s.pending & ~mask).?.value);
    try t.expectEqual(9, s.take(s.pending & ~mask).?.value);
    try t.expectEqual(0, s.pending & ~mask);
    try t.expectEqual(12, s.take(mask).?.sender);
    try t.expectEqual(0, s.pending);
}

test "queue exhaustion, ignored actions and stop/continue cancellation" {
    const t = std.testing;
    var s: State = .{};
    for (0..s.queue.queued.len) |_| try s.queue.post(.{ .sig = 64 });
    try t.expectError(error.WouldBlock, s.queue.post(.{ .sig = 35 }));
    s.setAction(64, .{ .handler = abi.SIG_IGN });
    try t.expectEqual(0, s.queue.count);
    try s.queue.post(.{ .sig = abi.SIGSTOP });
    s.cancelOpposite(abi.SIGCONT);
    try t.expectEqual(0, s.queue.pending);
    s.stopped = true;
    try s.queue.post(.{ .sig = abi.SIGUSR1 });
    s.cancelOpposite(abi.SIGKILL);
    try s.queue.post(.{ .sig = abi.SIGKILL });
    try t.expect(!s.stopped);
    try t.expectEqual(abi.SIGKILL, s.queue.take(s.queue.pending).?.sig);
}

test "fork, exec and one-shot handlers preserve only the specified state" {
    const t = std.testing;
    var s: State = .{};
    var caller: Local = .{ .mask = bit(abi.SIGUSR2), .stack = .{ .sp = 40000, .size = 8192, .flags = 0 } };
    s.setAction(abi.SIGUSR1, .{ .handler = 4000, .flags = abi.SA_RESETHAND, .mask = ~@as(u64, 0) });
    s.setAction(abi.SIGCHLD, .{ .handler = abi.SIG_IGN });
    try s.queue.post(.{ .sig = abi.SIGUSR2 });
    var child: State = .{};
    var local: Local = .{};
    child.inherit(&s);
    local.inherit(&caller, true);
    try t.expectEqual(caller.stack, local.stack);
    try t.expectEqual(0, child.queue.pending);
    try t.expectEqual(caller.mask, child.enter(&local, abi.SIGUSR1, child.actions[abi.SIGUSR1 - 1]));
    try t.expectEqual(0, local.mask & abi.unmaskable);
    try t.expectEqual(abi.SIG_DFL, child.actions[abi.SIGUSR1 - 1].handler);
    try t.expectEqual(4000, s.actions[abi.SIGUSR1 - 1].handler);
    s.exec();
    try t.expect(s.autoReap());
    try t.expectEqual(abi.SIG_DFL, s.actions[abi.SIGUSR1 - 1].handler);
    try t.expectEqual(caller.mask, s.queue.pending);
}

test "blocked child notification can be waited for or discarded on unmask" {
    var s: State = .{};
    var local: Local = .{};
    s.replaceMask(&local, bit(abi.SIGCHLD));
    try s.queue.post(.{ .sig = abi.SIGCHLD, .sender = 100 });
    try std.testing.expectEqual(100, s.queue.take(local.mask).?.sender);
    try s.queue.post(.{ .sig = abi.SIGCHLD, .sender = 101 });
    s.replaceMask(&local, 0);
    try std.testing.expectEqual(0, s.queue.pending);
}

test "a process signal chooses one eligible thread and a directed signal stays local" {
    const t = std.testing;
    var group: State = .{};
    var leader: Local = .{ .mask = bit(abi.SIGUSR1), .stack = .{ .sp = 40000, .size = 8192, .flags = 0 } };
    var peer: Local = .{};
    peer.inherit(&leader, false);
    try t.expectEqual(leader.mask, peer.mask);
    try t.expectEqual(abi.SS_DISABLE, peer.stack.flags);
    group.replaceMask(&peer, 0);
    try group.queue.post(.{ .sig = abi.SIGUSR1 });
    try peer.queue.post(.{ .sig = abi.SIGUSR2 });
    var remaining = group.queue.pending;
    try t.expect(!leader.select(&remaining));
    try t.expect(peer.select(&remaining));
    try t.expectEqual(0, remaining);
    try t.expect(group.next(&leader) == null);
    try t.expectEqual(abi.SIGUSR2, group.next(&peer).?.sig);
    try t.expectEqual(abi.SIGUSR1, group.next(&peer).?.sig);
    try t.expect(group.next(&peer) == null);
}

test "timer records carry the kernel ID, value and saturated overrun across both signal ABIs" {
    const t = std.testing;
    const sig = abi.SIGRTMIN + 1;
    const value = 0x1234_5678_9abc_def0;
    var queue = Queue{};
    try queue.post(.timer(sig, 19, value, 2));
    try t.expect(queue.mergeTimer(sig, 20, 4) == .absent);
    try t.expect(queue.mergeTimer(sig, 19, 4) == .merged);
    const record = queue.reserve(bit(sig)).?;
    try t.expectEqual(19, record.info().timerId());
    try t.expectEqual(6, record.info().timerOverrun());
    try t.expectEqual(0, record.descriptor().pid);
    try t.expectEqual(19, record.descriptor().tid);
    try t.expectEqual(value, record.descriptor().ptr);
    try t.expectEqual(6, record.descriptor().overrun);
    try t.expect(queue.mergeTimer(sig, 19, 5) == .held);
    queue.finish(sig, false);
    try t.expect(queue.mergeTimer(sig, 19, std.math.maxInt(u64)) == .merged);
    try t.expectEqual(std.math.maxInt(i32), queue.take(bit(sig)).?.info().timerOverrun());
}

test "deleting one timer preserves unrelated signals and reservations" {
    const t = std.testing;
    const sig = abi.SIGRTMIN + 2;
    var q = Queue{};
    try q.post(.timer(sig, 1, 0, 0));
    try q.post(.timer(sig, 2, 0, 0));
    try q.post(.{ .sig = sig, .sender = 1 });
    _ = q.reserve(bit(sig)).?;
    q.discardTimer(sig, 2);
    q.finish(sig, true);
    try t.expectEqual(0, q.take(bit(sig)).?.code);
    try q.post(.timer(sig, 3, 0, 0));
    try q.post(.timer(sig, 4, 0, 0));
    _ = q.reserve(bit(sig)).?;
    q.discardTimer(sig, 3);
    q.finish(sig, true);
    try t.expectEqual(4, q.take(bit(sig)).?.info().timerId());
    try q.post(.timer(abi.SIGALRM, 5, 0, 0));
    q.discardTimer(abi.SIGALRM, 5);
    try t.expectEqual(0, q.pending);
}
