//! Layer 3 scheduling permissions and priority selectors. The process
//! lifecycle lock stabilizes membership and limit updates. Scheduler calls
//! take one rank-6 queue at a time. User buffers stay in the personality.

const std = @import("std");
const p = @import("../../abi/posix.zig");
const fair = @import("../../ke/sched/fair.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const proc = @import("process.zig");

/// Convert a supported scheduler class to its public policy number.
pub fn number(class: fair.Class) u32 {
    return switch (class) {
        .normal => p.SCHED_OTHER,
        .batch => p.SCHED_BATCH,
        .idle => p.SCHED_IDLE,
    };
}

/// The zero static priority is the only legal value for time sharing.
/// Real-time ranges can be queried even without admission privileges.
pub fn range(policy: u32, high: bool) !u32 {
    return switch (policy) {
        p.SCHED_OTHER, p.SCHED_IDLE, p.SCHED_BATCH, p.SCHED_DEADLINE => 0,
        p.SCHED_RR, p.SCHED_FIFO => if (high) 99 else 1,
        else => error.InvalidArgument,
    };
}

fn niceValue(value: i32) i8 {
    return @intCast(std.math.clamp(value, -20, 19));
}

fn permitted(nice: i8, limit: u64) bool {
    return @as(u64, @intCast(20 - @as(i32, nice))) <= limit;
}

/// Unspecified fields preserve the current value. The three Linux update
/// APIs share validation and commit a complete setting under one queue lock.
pub const Change = struct {
    policy: ?u32 = null,
    priority: u32 = 0,
    nice: ?i32 = null,
    reset: ?bool = null,

    fn apply(self: Change, old: fair.Settings, limit: u64) !fair.Settings {
        const policy = self.policy orelse number(old.class);
        if (self.priority < try range(policy, false) or self.priority > try range(policy, true))
            return error.InvalidArgument;
        const class: fair.Class = switch (policy) {
            p.SCHED_OTHER => .normal,
            p.SCHED_BATCH => .batch,
            p.SCHED_IDLE => .idle,
            else => return error.Privileged,
        };
        const reset = self.reset orelse old.reset_on_fork;
        if (old.reset_on_fork and !reset) return error.Privileged;
        const nice = if (self.nice) |n| niceValue(n) else old.nice;
        if (nice < old.nice and !permitted(nice, limit)) return error.Privileged;
        if (old.class == .idle and class != .idle and !permitted(old.nice, limit)) return error.Privileged;
        return .{ .class = class, .nice = nice, .reset_on_fork = reset };
    }
};

fn lookup(tid: u32) !*proc.Task {
    if (tid == 0) return proc.currentTask();
    return proc.findTaskLocked(tid) orelse error.NoProcess;
}

/// Snapshot or change one live task, preserving fields omitted by the caller.
pub fn policyFor(tid: u32, next: ?Change) !fair.Settings {
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    const target = try lookup(tid);
    const old = scheduler.settings(target.thread);
    if (next) |change| {
        const value = try change.apply(old, target.process.limits.nice.current());
        if (!std.meta.eql(old, value)) scheduler.setSettings(target.thread, value);
        return value;
    }
    return old;
}

const Selection = struct {
    requested: ?i8,
    best: ?i8 = null,
    denied: bool = false,

    fn visit(self: *Selection, target: *proc.Task) void {
        var value = scheduler.settings(target.thread);
        self.best = @min(self.best orelse value.nice, value.nice);
        const next = self.requested orelse return;
        if (value.nice == next) return;
        if (value.nice > next and !permitted(next, target.process.limits.nice.current())) {
            self.denied = true;
            return;
        }
        value.nice = next;
        scheduler.setSettings(target.thread, value);
    }
};

/// Read the highest priority or change every eligible task in a selection.
/// A denied group member cannot undo a successful update to another member.
pub fn priority(which: u32, who: u32, requested: ?i32) !i8 {
    if (which > p.PRIO_USER) return error.InvalidArgument;
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    var query = Selection{ .requested = if (requested) |n| niceValue(n) else null };
    if (which == p.PRIO_PROCESS) {
        query.visit(try lookup(who));
    } else {
        if (which == p.PRIO_USER and who != 0) return error.NoProcess;
        const pgid = if (who == 0) proc.currentTask().process.membership.pgid else who;
        for (proc.tableLocked()) |entry| {
            const member = entry orelse continue;
            if (which == p.PRIO_PGRP and member.membership.pgid != pgid) continue;
            var node = member.tasks.first;
            while (node) |link| : (node = link.next) {
                const target = proc.Task.fromNode(link);
                if (!target.exiting) query.visit(target);
            }
        }
    }
    if (query.denied) return error.AccessDenied;
    return query.best orelse error.NoProcess;
}

test "policy validation distinguishes malformed, privileged and inherited requests" {
    const t = std.testing;
    const idle = try (Change{ .policy = p.SCHED_IDLE }).apply(.{}, 0);
    const other = Change{ .policy = p.SCHED_OTHER };
    try t.expectError(error.Privileged, other.apply(idle, 0));
    try t.expectEqual(fair.Class.normal, (try other.apply(idle, 20)).class);
    try t.expectError(error.InvalidArgument, (Change{ .policy = p.SCHED_RR }).apply(.{}, 0));
    try t.expectError(error.Privileged, (Change{ .policy = p.SCHED_FIFO, .priority = 1 }).apply(.{}, 0));
    try t.expectError(error.InvalidArgument, (Change{ .priority = 1 }).apply(.{}, 20));
    try t.expectError(error.InvalidArgument, (Change{ .policy = 4 }).apply(.{}, 20));
    try t.expectError(error.Privileged, (Change{ .reset = false }).apply(.{ .reset_on_fork = true }, 20));
    try t.expectEqual(99, try range(p.SCHED_RR, true));
}

test "nice permission checks apply the target ceiling after clamping" {
    const t = std.testing;
    const low = try (Change{ .nice = 1000 }).apply(.{}, 0);
    try t.expectEqual(19, low.nice);
    const restore = Change{ .nice = 4 };
    try t.expectError(error.Privileged, restore.apply(low, 15));
    try t.expectEqual(4, (try restore.apply(low, 16)).nice);
    try t.expectError(error.Privileged, (Change{ .nice = -1 }).apply(low, 20));
    try t.expectEqual(-20, niceValue(-1000));
}
