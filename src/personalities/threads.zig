//! Layer 4 Linux synchronization and thread queries. Snapshot task state
//! under the lifecycle lock and release it before any user access or wait.

const std = @import("std");
const abi = @import("../abi/posix.zig");
const proc = @import("../subsystems/proc/process.zig");
const futex = @import("../subsystems/proc/futex.zig");
const copy = @import("../mm/usercopy.zig");
const scheduler = @import("../ke/sched/scheduler.zig");
const time = @import("../ke/time.zig");
const percpu = @import("../ke/percpu.zig");
const neg = abi.negErrno;
const F = abi.Futex;

/// Decode the two meanings of argument four before entering a futex queue.
pub fn operate(p: *proc.Process, args: [6]u64) !i64 {
    const op: u32 = @truncate(args[1]);
    const private = op & F.private != 0;
    const cmd = op & ~(F.private | F.clock_realtime);
    const value: u32 = @truncate(args[2]);
    const bits: u32 = if (cmd == F.wait_bitset or cmd == F.wake_bitset) @truncate(args[5]) else F.any;
    if (op & F.clock_realtime != 0 and cmd != F.wait_bitset and cmd != F.wait) return neg(.ENOSYS);
    const space = p.image.space;
    switch (cmd) {
        F.wait, F.wait_bitset => {
            const deadline = if (args[3] == 0) std.math.maxInt(u64) else blk: {
                const ts = try copy.readUserValue(abi.Timespec, space, args[3]);
                const us = try ts.waitMicros();
                if (cmd == F.wait) break :blk time.uptimeUs() +| us;
                break :blk if (op & F.clock_realtime != 0) time.deadlineUs(us) else us;
            };
            try futex.wait(space, args[0], private, value, bits, deadline);
            return 0;
        },
        F.wake, F.wake_bitset => return try futex.wake(space, args[0], private, value, bits),
        F.requeue, F.cmp_requeue => {
            const limit: u32 = @truncate(args[3]);
            if (value > std.math.maxInt(i32) or limit > std.math.maxInt(i32)) return neg(.EINVAL);
            const compare: ?u32 = if (cmd == F.cmp_requeue) @truncate(args[5]) else null;
            return try futex.requeue(space, args[0], private, value, args[4], limit, compare);
        },
        else => return neg(.ENOSYS),
    }
}

/// Register an exit-time list, query its head or manage CPU affinity.
/// Zero selects the calling TID. Copy mask bytes outside the lifecycle lock.
pub fn query(p: *proc.Process, nr: u64, args: [6]u64) !i64 {
    const space = p.image.space;
    const size: u64 = @sizeOf(abi.RobustListHead);
    if (nr == abi.Sys.getcpu) {
        const cpu = percpu.current().cpu_id;
        const node: u32 = 0;
        if (args[0] != 0) try copy.writeUserValue(u32, space, args[0], &cpu);
        if (args[1] != 0) try copy.writeUserValue(u32, space, args[1], &node);
        return 0;
    }
    if (nr == abi.Sys.set_robust_list) {
        if (args[1] != size) return neg(.EINVAL);
        const guard = proc.lifecycleLock().lock();
        defer proc.lifecycleLock().unlock(guard);
        proc.currentTask().robust_head = args[0];
        return 0;
    }
    const writing = nr == abi.Sys.sched_setaffinity;
    var mask: u64 = 0;
    if (writing) {
        const bytes = std.mem.asBytes(&mask);
        const count = @min(args[1], bytes.len);
        if (count == 0) return neg(.EINVAL);
        try copy.copyFromUser(space, bytes[0..count], args[2]);
    } else if (nr == abi.Sys.sched_getaffinity and (args[1] < 8 or args[1] % 8 != 0)) return neg(.EINVAL);
    const info = blk: {
        const guard = proc.lifecycleLock().lock();
        defer proc.lifecycleLock().unlock(guard);
        if (args[0] > std.math.maxInt(i32)) return neg(.ESRCH);
        const task = if (args[0] == 0) proc.currentTask() else proc.findTaskLocked(@intCast(args[0])) orelse return neg(.ESRCH);
        if (nr == abi.Sys.get_robust_list and task.process != p) return neg(.EPERM);
        if (writing) {
            try scheduler.setAffinity(task.thread, mask);
            return 0;
        }
        break :blk .{ .head = task.robust_head, .allowed = task.thread.allowed.load(.acquire) };
    };
    if (nr == abi.Sys.get_robust_list) {
        try copy.writeUserValue(u64, space, args[2], &size);
        try copy.writeUserValue(u64, space, args[1], &info.head);
        return 0;
    }
    try copy.writeUserValue(u64, space, args[2], &info.allowed);
    return @sizeOf(u64);
}
