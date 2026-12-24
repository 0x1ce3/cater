//! Layer 4 Linux synchronization and thread queries. Snapshot task state
//! under the lifecycle lock and release it before any user access or wait.

const std = @import("std");
const abi = @import("cater_abi").posix;
const proc = @import("../../process/process.zig");
const futex = @import("../../process/futex.zig");
const copy = @import("../../memory/usercopy.zig");
const scheduler = @import("../../core/sched/scheduler.zig");
const time = @import("../../core/time.zig");
const percpu = @import("../../core/percpu.zig");
const neg = abi.negErrno;
const F = abi.Futex;

/// Translate both process creation calls before entering the process
/// layer. Check future extension bytes using bounded kernel stack space.
pub fn create(p: *proc.Process, frame: *const @import("../../hal/hal.zig").Trap.TrapFrame, nr: u64, raw: [6]u64) !i64 {
    const C = abi.Clone;
    const args = if (nr == abi.Sys.clone) raw else blk: {
        const size = raw[1];
        if (size < 64) return neg(.EINVAL);
        if (size > 4096) return neg(.E2BIG);
        var record: abi.CloneArgs = .{};
        const bytes = std.mem.asBytes(&record);
        try copy.copyFromUser(p.image.space, bytes[0..@min(size, bytes.len)], raw[0]);
        var at: usize = bytes.len;
        while (at < size) {
            var buf: [64]u8 = undefined;
            const chunk = buf[0..@min(buf.len, size - at)];
            try copy.copyFromUser(p.image.space, chunk, raw[0] + at);
            if (!std.mem.allEqual(u8, chunk, 0)) return neg(.E2BIG);
            at += chunk.len;
        }
        break :blk record.normalize() orelse return neg(.EINVAL);
    };
    if (C.isThread(args[0])) return try proc.cloneThread(p, frame, args);
    const mask = C.parent_settid | C.child_settid | C.child_cleartid | C.clear_sighand | C.settls;
    const kind = args[0] & ~mask;
    if (kind != abi.SIGCHLD and kind != C.vfork) return neg(.EINVAL);
    return try proc.cloneProcess(p, frame, .{
        .borrow = kind == C.vfork,
        .stack = args[1],
        .tls = if (args[0] & C.settls != 0) args[3] else null,
        .parent_tid = if (args[0] & C.parent_settid != 0) args[2] else null,
        .child_tid = if (args[0] & C.child_settid != 0) args[4] else null,
        .clear_tid = if (args[0] & C.child_cleartid != 0) args[4] else 0,
        .clear_handlers = args[0] & C.clear_sighand != 0,
    });
}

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
        F.wake_op => {
            const limit: u32 = @truncate(args[3]);
            if (value > std.math.maxInt(i32) or limit > std.math.maxInt(i32)) return neg(.EINVAL);
            const update = F.WakeOp.decode(@truncate(args[5])) orelse return neg(.ENOSYS);
            return try futex.wakeOp(space, args[0], private, value, args[4], limit, update);
        },
        F.requeue, F.cmp_requeue => {
            const limit: u32 = @truncate(args[3]);
            if (value > std.math.maxInt(i32) or limit > std.math.maxInt(i32)) return neg(.EINVAL);
            const compare: ?u32 = if (cmd == F.cmp_requeue) @truncate(args[5]) else null;
            return try futex.requeue(space, args[0], private, value, args[4], limit, compare);
        },
        else => return neg(.ENOSYS),
    }
}

/// Snapshot and validate the entire user array before publishing a waiter.
/// Linux interprets the optional timeout as an absolute clock reading.
pub fn waitVector(p: *proc.Process, args: [6]u64) !i64 {
    const n: u32 = @truncate(args[1]);
    const flags: u32 = @truncate(args[2]);
    if (args[0] == 0 or n == 0 or n > abi.FutexWait.limit or flags != 0) return neg(.EINVAL);
    const space = p.image.space;
    const deadline: u64 = if (args[3] == 0) std.math.maxInt(u64) else blk: {
        const clock: u32 = @truncate(args[4]);
        if (clock != abi.CLOCK_MONOTONIC and clock != abi.CLOCK_REALTIME) return neg(.EINVAL);
        const ts = try copy.readUserValue(abi.Timespec, space, args[3]);
        const us = try ts.waitMicros();
        break :blk if (clock == abi.CLOCK_REALTIME) time.deadlineUs(us) else us;
    };
    const allocator = @import("../../memory/slab.zig").allocator();
    const list = try allocator.alloc(abi.FutexWait, n);
    defer allocator.free(list);
    try copy.copyFromUser(space, std.mem.sliceAsBytes(list), args[0]);
    for (list) |item| if (!item.valid()) return neg(.EINVAL);
    return try futex.waitVector(space, list, deadline);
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
