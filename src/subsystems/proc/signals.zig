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

    /// Marshal a process ID, fault address or child status into siginfo_t.
    pub fn info(self: Event) abi.SigInfo {
        return .{ .signo = @intCast(self.sig), .code = self.code, .sender = self.sender, .value = self.value };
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

/// One process with a single user thread. Standard signals coalesce and
/// queued signals share a bounded FIFO. Priority follows signal number.
pub const State = struct {
    actions: [abi.SIGRTMAX]abi.SigAction = @splat(.{}),
    mask: u64 = 0,
    pending: u64 = 0,
    standard: [abi.SIGRTMIN - 1]Event = undefined,
    queued: [32]Event = undefined,
    count: usize = 0,
    stack: abi.SigStack = .{},
    restore_mask: ?u64 = null,
    stopped: bool = false,

    /// Copy the inherited subset before the child becomes runnable.
    pub fn inherit(self: *State, parent: *const State) void {
        self.actions = parent.actions;
        self.mask = parent.mask;
        self.stack = parent.stack;
    }

    /// Exec preserves ignored dispositions, blocked signals and pending data.
    pub fn exec(self: *State) void {
        for (&self.actions) |*action| {
            if (action.handler != abi.SIG_IGN) action.* = .{};
        }
        self.stack = .{};
        self.restore_mask = null;
    }

    /// Linux ignores invalid mask bits for uncatchable signals.
    pub fn setAction(self: *State, sig: u32, action: abi.SigAction) void {
        self.actions[sig - 1] = .{
            .handler = action.handler,
            .mask = action.mask & ~abi.unmaskable,
            .flags = action.flags & (abi.SA_NOCLDSTOP | abi.SA_NOCLDWAIT | abi.SA_SIGINFO | abi.SA_ONSTACK | abi.SA_RESTART | abi.SA_NODEFER | abi.SA_RESETHAND),
        };
        if (self.ignores(sig)) self.discard(sig);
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

    /// Return the set that can currently interrupt this thread.
    pub fn ready(self: *const State) u64 {
        return self.pending & ~self.mask;
    }

    /// A blocked default-ignored signal can be collected synchronously.
    /// Discard it on unmask so it cannot spuriously interrupt a wait.
    pub fn replaceMask(self: *State, mask: u64) void {
        self.mask = mask & ~abi.unmaskable;
        var candidates = self.ready();
        while (candidates != 0) : (candidates &= candidates - 1) {
            const sig: u32 = @as(u32, @ctz(candidates)) + 1;
            if (self.ignores(sig)) self.discard(sig);
        }
    }

    fn discard(self: *State, sig: u32) void {
        self.pending &= ~bit(sig);
        if (sig < abi.SIGRTMIN) return;
        var keep: usize = 0;
        for (self.queued[0..self.count]) |event| {
            if (event.sig == sig) continue;
            self.queued[keep] = event;
            keep += 1;
        }
        self.count = keep;
    }

    /// Post a validated signal. A blocked default-ignored signal can still
    /// be selected by sigtimedwait, in particular a blocked SIGCHLD.
    pub fn post(self: *State, event: Event) error{WouldBlock}!void {
        const sig = event.sig;
        const flag = bit(sig);
        if (sig == abi.SIGCONT or sig == abi.SIGKILL) {
            self.stopped = false;
            self.pending &= ~stop_mask;
        }
        if (flag & stop_mask != 0) self.pending &= ~bit(abi.SIGCONT);
        if (self.ignores(sig) and self.mask & flag == 0) return;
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
    pub fn take(self: *State, eligible: u64) ?Event {
        const selected = self.pending & eligible;
        if (selected == 0) return null;
        const sig: u32 = if (selected & bit(abi.SIGKILL) != 0) abi.SIGKILL else @as(u32, @ctz(selected)) + 1;
        self.pending &= ~bit(sig);
        if (sig < abi.SIGRTMIN) return self.standard[sig - 1];
        for (self.queued[0..self.count], 0..) |event, i| {
            if (event.sig != sig) continue;
            std.mem.copyForwards(Event, self.queued[i .. self.count - 1], self.queued[i + 1 .. self.count]);
            self.count -= 1;
            for (self.queued[i..self.count]) |remaining| {
                if (remaining.sig == sig) {
                    self.pending |= bit(sig);
                    break;
                }
            }
            return event;
        }
        unreachable;
    }

    /// Enter a handler and return the mask for its saved user context.
    pub fn enter(self: *State, sig: u32, action: abi.SigAction) u64 {
        const previous = self.restore_mask orelse self.mask;
        self.restore_mask = null;
        self.mask |= action.mask;
        if (action.flags & abi.SA_NODEFER == 0) self.mask |= bit(sig);
        if (action.flags & abi.SA_RESETHAND != 0) self.actions[sig - 1] = .{};
        return previous;
    }
};

test "standard signals coalesce and real-time signals preserve sender order" {
    const t = std.testing;
    var s: State = .{};
    s.mask = bit(abi.SIGUSR1);
    try s.post(.{ .sig = abi.SIGUSR1, .sender = 12 });
    try s.post(.{ .sig = abi.SIGUSR1, .sender = 13 });
    try s.post(.{ .sig = 64, .value = 9 });
    try s.post(.{ .sig = 35, .value = 42 });
    try s.post(.{ .sig = 35, .value = 43 });
    try t.expectEqual(42, s.take(s.ready()).?.value);
    try t.expectEqual(43, s.take(s.ready()).?.value);
    try t.expectEqual(9, s.take(s.ready()).?.value);
    try t.expectEqual(0, s.ready());
    try t.expectEqual(12, s.take(s.mask).?.sender);
    try t.expectEqual(0, s.pending);
}

test "queue exhaustion, ignored actions and stop/continue cancellation" {
    const t = std.testing;
    var s: State = .{};
    for (0..s.queued.len) |_| try s.post(.{ .sig = 64 });
    try t.expectError(error.WouldBlock, s.post(.{ .sig = 35 }));
    s.setAction(64, .{ .handler = abi.SIG_IGN });
    try t.expectEqual(0, s.count);
    try s.post(.{ .sig = abi.SIGSTOP });
    try s.post(.{ .sig = abi.SIGCONT });
    try t.expectEqual(0, s.pending);
    s.stopped = true;
    try s.post(.{ .sig = abi.SIGUSR1 });
    try s.post(.{ .sig = abi.SIGKILL });
    try t.expect(!s.stopped);
    try t.expectEqual(abi.SIGKILL, s.take(s.ready()).?.sig);
}

test "fork, exec and one-shot handlers preserve only the specified state" {
    const t = std.testing;
    var s: State = .{};
    s.setAction(abi.SIGUSR1, .{ .handler = 4000, .flags = abi.SA_RESETHAND, .mask = ~@as(u64, 0) });
    s.setAction(abi.SIGCHLD, .{ .handler = abi.SIG_IGN });
    s.mask = bit(abi.SIGUSR2);
    try s.post(.{ .sig = abi.SIGUSR2 });
    var child: State = .{};
    child.inherit(&s);
    try t.expectEqual(0, child.pending);
    try t.expectEqual(s.mask, child.enter(abi.SIGUSR1, child.actions[abi.SIGUSR1 - 1]));
    try t.expectEqual(0, child.mask & abi.unmaskable);
    try t.expectEqual(abi.SIG_DFL, child.actions[abi.SIGUSR1 - 1].handler);
    try t.expectEqual(4000, s.actions[abi.SIGUSR1 - 1].handler);
    s.exec();
    try t.expect(s.autoReap());
    try t.expectEqual(abi.SIG_DFL, s.actions[abi.SIGUSR1 - 1].handler);
    try t.expectEqual(s.mask, s.pending);
}

test "blocked child notification can be waited for or discarded on unmask" {
    var s: State = .{};
    s.replaceMask(bit(abi.SIGCHLD));
    try s.post(.{ .sig = abi.SIGCHLD, .sender = 100 });
    try std.testing.expectEqual(100, s.take(s.mask).?.sender);
    try s.post(.{ .sig = abi.SIGCHLD, .sender = 101 });
    s.replaceMask(0);
    try std.testing.expectEqual(0, s.ready());
}
