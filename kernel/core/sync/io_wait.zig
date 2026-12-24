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
    // Only single-source probes feed persistent subscriptions. Each file
    // watches at most its own identity and one transport or peer identity.
    filters: [2]u16 = @splat(all),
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
        self.watchFiltered(key, all);
    }

    /// Restrict which changes at this key represent new edges. A transient
    /// waiter still rescans on any change, including loss of readiness.
    pub fn watchFiltered(self: *Waiter, key: usize, edges: u16) void {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.used == 0) active.append(&self.node);
        if (self.used < self.filters.len) self.filters[self.used] = edges;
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

const all = std.math.maxInt(u16);
const Link = struct {
    node: std.DoublyLinkedList.Node = .{},
    observer: *Observer,
    key: usize,
    edges: u16,
};

// No allocation or VFS callback in the producer's interrupt path.
var buckets: [128]std.DoublyLinkedList = @splat(.{});

fn bucket(key: usize) *std.DoublyLinkedList {
    return &buckets[((key >> 3) ^ (key >> 10)) % buckets.len];
}

/// Forward device changes to an aggregate key between polling calls.
/// The owner serializes update and cancel with its own lifetime lock.
/// Only the rank-4 lock touches active links and undelivered edge bits.
pub const Observer = struct {
    links: [2]Link = undefined,
    used: usize = 0,
    target: usize = 0,
    pending: u16 = 0,

    fn removeLocked(self: *Observer) void {
        for (self.links[0..self.used]) |*link| bucket(link.key).remove(&link.node);
        self.used = 0;
    }

    /// Transfer a registered probe before dropping its stack storage.
    /// A racing change forces another scan even on first registration.
    pub fn update(self: *Observer, target: *const anyopaque, probe: *Waiter) u16 {
        const guard = lock.lock();
        defer lock.unlock(guard);
        self.removeLocked();
        self.target = @intFromPtr(target);
        for (probe.keys[0..probe.used], 0..) |key, i| {
            const link = &self.links[i];
            link.* = .{ .observer = self, .key = key, .edges = probe.filters[i] };
            bucket(key).append(&link.node);
        }
        self.used = probe.used;
        if (probe.notified) forwardLocked(self.target, 0, 1);
        const edges = self.pending;
        self.pending = 0;
        return edges;
    }

    /// Unregister both keys before freeing or disabling the owner.
    pub fn cancel(self: *Observer) void {
        const guard = lock.lock();
        defer lock.unlock(guard);
        self.removeLocked();
        self.pending = 0;
    }
};

/// Wake matching waits only. Producers publish the state change first,
/// releasing any same-rank ring lock before entering this IRQ-safe path.
pub fn notify(source: *const anyopaque) void {
    notifyKey(@intFromPtr(source));
}

/// A final close can release the last object reference before signaling.
pub fn notifyKey(key: usize) void {
    notifyKeyEvents(key, all);
}

/// Invalidate snapshots and tag the directions with new activity.
pub fn notifyEvents(source: *const anyopaque, events: u16) void {
    notifyKeyEvents(@intFromPtr(source), events);
}

/// As notifyEvents, using an identity captured before dropping a lock.
pub fn notifyKeyEvents(key: usize, events: u16) void {
    const guard = lock.lock();
    defer lock.unlock(guard);
    forwardLocked(key, events, 2);
}

// VFS enforces at most two levels of aggregate descriptors. Bound the
// forwarding depth independently here to keep IRQ stack use predictable.
fn forwardLocked(key: usize, events: u16, comptime remaining: u8) void {
    wakeLocked(key);
    if (remaining == 0) return;
    var cursor = bucket(key).first;
    while (cursor) |node| : (cursor = node.next) {
        const link: *Link = @fieldParentPtr("node", node);
        if (link.key != key) continue;
        const edges = events & link.edges;
        link.observer.pending |= edges;
        forwardLocked(link.observer.target, if (edges == 0) 0 else all, remaining - 1);
    }
}

fn wakeLocked(key: usize) void {
    var cursor = active.first;
    while (cursor) |node| : (cursor = node.next) {
        const waiter: *Waiter = @fieldParentPtr("node", node);
        if (waiter.notified or std.mem.indexOfScalar(usize, waiter.keys[0..waiter.used], key) == null) continue;
        waiter.notified = true;
        if (waiter.parked) |thread| scheduler.wakeIo(thread);
    }
}
