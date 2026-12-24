//! Layer 4 poll and select waits. Snapshot input before any output.
//! Reacquire file descriptions on every scan after watching the fd table,
//! then release them before parking. A signal mask lasts for one syscall.

const std = @import("std");
const p = @import("cater_abi").posix;
const io_wait = @import("../../core/sched/io_wait.zig");
const time = @import("../../core/time.zig");
const scheduler = @import("../../core/sched/scheduler.zig");
const copy = @import("../../memory/usercopy.zig");
const Process = @import("../../process/process.zig").Process;
const fd_table = @import("../../process/fd_table.zig");
const common = @import("common.zig");
const sets = @import("select_sets.zig");

/// Dispatch pselect6 and ppoll using one interruptible scan implementation.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        p.Sys.ppoll => poll(proc, args, false) catch |err| common.mapError(err),
        p.Sys.pselect6 => select(proc, args, false) catch |err| common.mapError(err),
        else => unreachable,
    };
}

/// Legacy poll passes milliseconds by value. Select uses a mutable timeval.
pub fn legacy(proc: *Process, call: @import("cater_abi").linux_call.Call) i64 {
    return switch (call.format) {
        .poll => poll(proc, call.args, true) catch |err| common.mapError(err),
        .select => select(proc, call.args, true) catch |err| common.mapError(err),
        else => unreachable,
    };
}

fn pollOne(proc: *Process, entry: p.PollFd, waiter: ?*io_wait.Waiter) u16 {
    if (entry.fd < 0) return 0;
    const file = proc.fd_table.getRetained(@intCast(entry.fd)) catch return p.POLLNVAL;
    defer file.release();
    const node = file.vnode;
    return if (node.ops.poll) |snapshot| snapshot(node, waiter) else p.POLLIN | p.POLLOUT;
}

noinline fn wait(proc: *Process, entries: []p.PollFd, deadline: u64, comptime selecting: bool) !i64 {
    var keys: [2 * fd_table.max_fds + 2]usize = undefined;
    while (true) {
        var waiter = io_wait.Waiter{ .keys = &keys };
        defer waiter.cancel();
        const can_wait = time.uptimeUs() < deadline;
        if (can_wait and entries.len != 0) waiter.watch(&proc.fd_table);
        scheduler.currentThread().io_stats.scans +|= 1;
        var count: i64 = 0;
        for (entries) |*entry| {
            const ready = pollOne(proc, entry.*, if (can_wait) &waiter else null);
            if (selecting) {
                entry.revents = try sets.result(entry.*, ready);
                count += @popCount(entry.revents);
            } else {
                entry.revents = entry.result(ready);
                count += @intFromBool(entry.revents != 0);
            }
        }
        if (count != 0 or !can_wait) return count;
        try waiter.waitInterruptible(deadline);
    }
}

fn poll(proc: *Process, args: [6]u64, comptime old: bool) !i64 {
    if (args[1] > fd_table.max_fds) return error.InvalidArgument;
    if (!old) try common.waitMask(proc, args[3], args[4]);
    const deadline = if (!old) try common.waitDeadline(proc, args[2]) else blk: {
        const ms: i32 = @bitCast(@as(u32, @truncate(args[2])));
        break :blk if (ms < 0) std.math.maxInt(u64) else time.uptimeUs() +| @as(u64, @intCast(ms)) * 1000;
    };
    var storage: [fd_table.max_fds]p.PollFd = undefined;
    const entries = storage[0..args[1]];
    if (entries.len != 0) try copy.copyFromUser(proc.image.space, std.mem.sliceAsBytes(entries), args[0]);
    const count = try wait(proc, entries, deadline, false);
    for (entries, 0..) |*entry, i| {
        const out = args[0] + i * @sizeOf(p.PollFd) + @offsetOf(p.PollFd, "revents");
        try copy.writeUserValue(u16, proc.image.space, out, &entry.revents);
    }
    return count;
}

fn select(proc: *Process, args: [6]u64, comptime old: bool) !i64 {
    comptime std.debug.assert(fd_table.max_fds == @bitSizeOf(u64));
    const nfds = args[0];
    if (nfds > p.FdSet.capacity) return error.InvalidArgument;
    const space = proc.image.space;
    const deadline = if (!old or args[4] == 0) try common.waitDeadline(proc, args[4]) else blk: {
        const tv = try copy.readUserValue(p.Timeval, space, args[4]);
        break :blk time.uptimeUs() +| try tv.toMicros();
    };
    if (!old and args[5] != 0) {
        const mask = try copy.readUserValue(p.PselectMask, space, args[5]);
        try common.waitMask(proc, mask.address, mask.size);
    }
    var scratch = p.FdSet{};
    const words = scratch.words[0 .. (nfds + 63) / 64];
    var input: [3]u64 = @splat(0);
    for (args[1..4], &input) |addr, *bits| {
        if (addr == 0 or nfds == 0) continue;
        try copy.copyFromUser(space, std.mem.sliceAsBytes(words), addr);
        bits.* = try sets.checkedWord(words, nfds);
    }
    var storage: [fd_table.max_fds]p.PollFd = undefined;
    const entries = sets.prepare(input, &storage);
    // The raw syscall writes back remaining time, unlike the libc wrapper.
    // A read-only timeout must not discard successfully selected results.
    defer if (args[4] != 0) {
        const us = deadline -| time.uptimeUs();
        const remaining = if (old) p.Timeval.fromMicros(us) else p.Timespec{ .tv_sec = @intCast(us / 1_000_000), .tv_nsec = @intCast(us % 1_000_000 * 1000) };
        copy.writeUserValue(@TypeOf(remaining), space, args[4], &remaining) catch {};
    };
    const count = try wait(proc, entries, deadline, true);
    @memset(words, 0);
    for (args[1..4], sets.output(entries)) |addr, bits| {
        if (addr == 0 or nfds == 0) continue;
        words[0] = bits;
        try copy.copyToUser(space, addr, std.mem.sliceAsBytes(words));
    }
    return count;
}
