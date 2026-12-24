//! Fair FIFO Ticket `IrqSpinLock` with per-CPU spinlock depth tracking.
//!
//! Disables local CPU interrupts before acquiring the ticket lock and tracks
//! `PerCpu.spinlock_depth` so preemption and illegal sleep-while-atomic bugs
//! are prevented deterministically across all SMP CPUs.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const percpu = @import("../percpu.zig");
const lock_order = @import("lock_order.zig");

/// Acquisition order checked for nested locks.
pub const LockRank = lock_order.LockRank;

/// RAII-style interrupt-state token returned by `IrqSpinLock.lock()`.
pub const IrqGuard = struct {
    saved_irq: usize,
    ticket: u32,
};

/// Fair FIFO ticket spinlock that masks local CPU interrupts while held.
pub const IrqSpinLock = struct {
    next_ticket: std.atomic.Value(u32) = .init(0),
    now_serving: std.atomic.Value(u32) = .init(0),
    rank: LockRank = .object_handle,

    /// Initializes an unlocked `IrqSpinLock` tagged with its hierarchy `rank`.
    pub fn init(rank: LockRank) IrqSpinLock {
        return .{ .rank = rank };
    }

    /// Saves and masks local IRQs, increments `PerCpu.spinlock_depth`, and acquires the ticket lock.
    pub fn lock(self: *IrqSpinLock) IrqGuard {
        const saved = hal.Cpu.saveAndDisableIrq();
        percpu.current().spinlock_depth += 1;

        const my_ticket = self.next_ticket.fetchAdd(1, .monotonic);
        while (self.now_serving.load(.acquire) != my_ticket) {
            hal.Cpu.pause();
        }
        return .{
            .saved_irq = saved,
            .ticket = my_ticket,
        };
    }

    /// Releases the ticket lock, decrements `PerCpu.spinlock_depth`, and restores local IRQs.
    pub fn unlock(self: *IrqSpinLock, guard: IrqGuard) void {
        self.now_serving.store(guard.ticket +% 1, .release);
        const cpu = percpu.current();
        std.debug.assert(cpu.spinlock_depth > 0);
        cpu.spinlock_depth -= 1;
        hal.Cpu.restoreIrq(guard.saved_irq);
    }

    /// Releases the ticket lock WITHOUT restoring IRQs (used when handing off under another held lock).
    pub fn unlockKeepIrqDisabled(self: *IrqSpinLock, guard: IrqGuard) void {
        self.now_serving.store(guard.ticket +% 1, .release);
        const cpu = percpu.current();
        std.debug.assert(cpu.spinlock_depth > 0);
        cpu.spinlock_depth -= 1;
    }

    /// Returns true if the lock is currently held by any CPU.
    pub fn isLocked(self: *const IrqSpinLock) bool {
        return self.next_ticket.load(.acquire) != self.now_serving.load(.acquire);
    }
};
