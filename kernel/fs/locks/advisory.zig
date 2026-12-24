//! Layer 3 global advisory lock registry keyed by stable vnode numbers.
//! The rank-4 lock follows FdTable. The caller pins its open description.
//! All wait registration, wakeups and printing happen outside this lock.

const std = @import("std");
const io_wait = @import("../../core/sched/io_wait.zig");
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;
const state = @import("state.zig");

/// Granted ranges across all files, including whole-file locks.
pub const capacity = 256;
/// Maximum concurrent blocking operations.
pub const max_waiters = 128;
/// Shared normalized request for descriptor lookup and the syscall boundary.
pub const Record = state.Record;
/// Failure to change a lock always leaves POSIX and OFD grants intact.
pub const Error = error{ WouldBlock, NoLocks, Deadlock };

var guard_lock = IrqSpinLock.init(.ipc_channel);
var records: state.Table(capacity, max_waiters) = .{};

// Addresses partition wait subscriptions by inode without retaining a
// vnode. A hash collision only causes a harmless recheck after waking.
const wait_keys: [256]u8 = @splat(0);

fn waitKey(ino: u64) *const u8 {
    return &wait_keys[ino % wait_keys.len];
}

/// Sample the first conflicting record. Usercopy happens after return.
pub fn query(req: Record) ?Record {
    const guard = guard_lock.lock();
    defer guard_lock.unlock(guard);
    return records.conflict(req);
}

/// Return false only if the waiter was registered. A caller converting a
/// whole-file lock may have to wake other waiters before starting its wait.
pub fn attempt(req: Record, token: ?usize) Error!bool {
    var notify = false;
    defer if (notify) io_wait.notify(waitKey(req.ino));
    const guard = guard_lock.lock();
    defer guard_lock.unlock(guard);
    notify = records.dropConversion(req) and records.needsWake(req.ino, null);
    if (records.conflict(req) != null) {
        try records.block(token orelse return error.WouldBlock, req);
        return false;
    }
    notify = try records.change(req) and records.needsWake(req.ino, null);
    return true;
}

/// Watch for changes before checking the grant table. Registration also
/// covers releases through an unrelated alias of an open description.
pub fn watch(waiter: *io_wait.Waiter, ino: u64) void {
    waiter.watch(waitKey(ino));
}

/// Remove an interrupted or woken waiter before the syscall retries.
pub fn cancel(token: usize) void {
    const guard = guard_lock.lock();
    defer guard_lock.unlock(guard);
    records.cancel(token);
}

fn release(ino: u64, key: usize, process: bool) void {
    const guard = guard_lock.lock();
    const changed = records.release(ino, key, process);
    // A close can invalidate an F_SETLKW even when this process holds
    // no grant. The descriptor table is still locked until slot removal.
    const notify = if (changed) records.needsWake(ino, null) else process and records.needsWake(ino, key);
    guard_lock.unlock(guard);
    if (notify) io_wait.notify(waitKey(ino));
}

/// Called while removing a slot, before the file table is unlocked.
pub fn closeSlot(ino: u64, table: *const anyopaque) void {
    release(ino, @intFromPtr(table), true);
}

/// Only the last strong reference ends description-owned locks.
pub fn closeDescription(ino: u64, file: *const anyopaque) void {
    release(ino, @intFromPtr(file), false);
}

/// A consistent snapshot for procfs. None of the opaque identities in
/// this structure may cross the kernel boundary.
pub const Snapshot = struct {
    granted: [capacity]Record = undefined,
    waiting: [max_waiters]Record = undefined,
    held: usize = 0,
    pending: usize = 0,

    /// Copy only live rows. A new operation can proceed during formatting.
    pub fn collect(self: *Snapshot) void {
        const guard = guard_lock.lock();
        defer guard_lock.unlock(guard);
        self.held = records.grants().len;
        @memcpy(self.granted[0..self.held], records.grants());
        self.pending = records.waits().len;
        for (records.waits(), 0..) |wait, i| self.waiting[i] = wait.request;
    }
};
