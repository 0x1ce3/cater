//! Sleepable kernel `Mutex` (Lock Rank 1).
//!
//! May only be acquired from thread context with interrupts enabled and
//! `PerCpu.spinlock_depth == 0`. Contended callers suspend cleanly on an
//! intrusive `WaitQueue` and are awakened in FIFO order when the owner unlocks.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const percpu = @import("../percpu.zig");
const spinlock = @import("spinlock.zig");
const wait_queue = @import("wait_queue.zig");
const scheduler = @import("../sched/scheduler.zig");
const thread_mod = @import("../sched/thread.zig");

/// Sleepable mutual exclusion lock for thread-context critical sections.
pub const Mutex = struct {
    guard_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    locked: bool = false,
    owner: ?*thread_mod.Thread = null,
    waiters: wait_queue.WaitQueue = .{},

    /// Acquires the mutex, sleeping if another thread currently owns it.
    pub fn lock(self: *Mutex) void {
        std.debug.assert(percpu.current().spinlock_depth == 0);
        std.debug.assert(hal.Cpu.irqEnabled());

        const self_thread = scheduler.currentThread();
        while (true) {
            const guard = self.guard_lock.lock();
            if (!self.locked) {
                self.locked = true;
                self.owner = self_thread;
                self.guard_lock.unlock(guard);
                return;
            }
            self.waiters.sleepLocked(&self.guard_lock, guard);
        }
    }

    /// Releases the mutex and wakes one waiting thread if contended.
    pub fn unlock(self: *Mutex) void {
        const guard = self.guard_lock.lock();
        std.debug.assert(self.locked);
        std.debug.assert(self.owner == scheduler.currentThread());
        self.locked = false;
        self.owner = null;
        _ = self.waiters.wakeOne();
        self.guard_lock.unlock(guard);
    }
};
