//! Intrusive thread `WaitQueue` for sleepable kernel synchronization primitives.
//!
//! Designed to pair with an external `IrqSpinLock` via `sleepLocked` so waiter
//! insertion and thread state transition occur atomically with respect to
//! cross-CPU wakeups (preventing lost wakeups on SMP).

const std = @import("std");
const spinlock = @import("spinlock.zig");
const thread_mod = @import("../sched/thread.zig");
const scheduler = @import("../sched/scheduler.zig");

/// Intrusive FIFO queue of blocked kernel threads.
pub const WaitQueue = struct {
    list: std.DoublyLinkedList = .{},

    /// Atomically sleeps the calling thread on this queue while releasing `ext_lock`.
    ///
    /// Caller MUST hold `ext_lock` with `ext_guard` and MUST have `spinlock_depth == 1`
    /// (holding only `ext_lock`). Returns with `ext_lock` released and IRQs restored.
    pub fn sleepLocked(
        self: *WaitQueue,
        ext_lock: *spinlock.IrqSpinLock,
        ext_guard: spinlock.IrqGuard,
    ) void {
        scheduler.blockCurrentOnWaitList(ext_lock, ext_guard, &self.list);
    }

    /// Pops and wakes the oldest waiting thread, if any. Caller must hold the protecting lock.
    pub fn wakeOne(self: *WaitQueue) bool {
        if (self.list.popFirst()) |node| {
            const t: *thread_mod.Thread = @fieldParentPtr("wait_node", node);
            scheduler.wakeThread(t);
            return true;
        }
        return false;
    }

    /// Pops and wakes all currently waiting threads. Caller must hold the protecting lock.
    pub fn wakeAll(self: *WaitQueue) usize {
        var count: usize = 0;
        while (self.wakeOne()) {
            count += 1;
        }
        return count;
    }

    /// Returns true if no threads are waiting.
    pub fn isEmpty(self: *const WaitQueue) bool {
        return self.list.first == null;
    }
};
