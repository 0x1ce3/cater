//! Layer 1 event subscriptions for descriptor and transport waits.
//! The rank-4 lock protects stack registrations, including notification
//! during a scan. Only the home run queue arbitrates timeout versus wake.

const std = @import("std");
const scheduler = @import("../sched/scheduler.zig");
const IrqSpinLock = @import("spinlock.zig").IrqSpinLock;
const time = @import("../time.zig");

var lock = IrqSpinLock.init(.ipc_channel);
var active: std.DoublyLinkedList = .{};

/// A one-shot registration. Storage belongs to the caller until cancel.
/// Keys are identity tokens only. The list never dereferences a device,
/// descriptor or socket after the caller drops its temporary reference.
pub const Waiter = struct {
    keys: []usize,
    used: usize = 0,
    node: std.DoublyLinkedList.Node = .{},
    notified: bool = false,
    wake_at: u64 = std.math.maxInt(u64),
    parked: ?*scheduler.Thread = null,

    /// Subscribe before sampling readiness. A later event either invalidates
    /// the scan or wakes the sleeper after the scheduler takes the lock.
    pub fn watch(self: *Waiter, source: *const anyopaque) void {
        self.watchKey(@intFromPtr(source));
    }

    /// Subscribe to an identity captured under a transport lock. The producer
    /// rechecks its generation after registration and never dereferences a key.
    pub fn watchKey(self: *Waiter, key: usize) void {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.used == 0) active.append(&self.node);
        self.keys[self.used] = key;
        self.used += 1;
    }

    /// A polled source can become readable from the passage of time alone.
    /// Each scan starts fresh and carries the earliest deadline into park.
    pub fn limit(self: *Waiter, deadline: u64) void {
        self.wake_at = @min(self.wake_at, deadline);
    }

    /// Remove every key at once, including on immediate readiness or error.
    pub fn cancel(self: *Waiter) void {
        if (self.used == 0) return;
        const guard = lock.lock();
        defer lock.unlock(guard);
        active.remove(&self.node);
        self.used = 0;
    }

    /// Reserve one extra key for interruption. Subscribe before reading the
    /// flag so a concurrent signal cannot disappear between scan and park.
    /// Internal kernel waits continue to use wait() and ignore this source.
    pub fn waitInterruptible(self: *Waiter, deadline: u64) error{Interrupted}!void {
        const interrupted = &scheduler.currentThread().io_interrupted;
        self.watch(interrupted);
        if (interrupted.load(.acquire)) return error.Interrupted;
        self.wait(deadline);
        if (interrupted.load(.acquire)) return error.Interrupted;
    }

    /// Park once and recheck the original predicate on return, even after
    /// timeout. A concurrent event can become visible at the same deadline.
    pub fn wait(self: *Waiter, requested: u64) void {
        const deadline = @min(requested, self.wake_at);
        const thread = scheduler.currentThread();
        const guard = lock.lock();
        if (self.notified or time.uptimeUs() >= deadline) {
            thread.io_stats.avoided_sleeps +|= 1;
            lock.unlock(guard);
            return;
        }
        self.parked = thread;
        thread.io_stats.sleeps +|= 1;
        if (scheduler.waitIoLocked(&lock, guard, deadline)) {
            thread.io_stats.timeouts +|= 1;
        } else thread.io_stats.notifications +|= 1;
    }
};

/// Wake matching waits only. Producers publish the state change first,
/// releasing any same-rank ring lock before entering this IRQ-safe path.
pub fn notify(source: *const anyopaque) void {
    notifyKey(@intFromPtr(source));
}

/// A final close can release the last object reference before signaling.
pub fn notifyKey(key: usize) void {
    const guard = lock.lock();
    defer lock.unlock(guard);
    var cursor = active.first;
    while (cursor) |node| : (cursor = node.next) {
        const waiter: *Waiter = @fieldParentPtr("node", node);
        if (waiter.notified or std.mem.indexOfScalar(usize, waiter.keys[0..waiter.used], key) == null) continue;
        waiter.notified = true;
        if (waiter.parked) |thread| scheduler.wakeIo(thread);
    }
}
