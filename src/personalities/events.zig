//! Layer 4 Linux event and timer descriptors. Retain one open description
//! for each operation. All record transfers use the kernel usercopy path
//! outside descriptor table and event source locks.

const std = @import("std");
const abi = @import("../abi/posix.zig");
const copy = @import("../mm/usercopy.zig");
const heap = @import("../mm/slab.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const FileObject = @import("../subsystems/vfs/file_object.zig").FileObject;
const EventPoll = @import("../subsystems/vfs/event_poll.zig").EventPoll;
const time = @import("../ke/time.zig");
const scheduler = @import("../ke/sched/scheduler.zig");
const io_wait = @import("../ke/sync/io_wait.zig");
const EventFile = @import("../subsystems/vfs/event_file.zig").EventFile;
const common = @import("posix_common.zig");
const neg = abi.negErrno;
const mapError = common.mapError;

/// Dispatch Linux counter, timer and polling operations.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        abi.Sys.epoll_create1 => create(proc, nr, 0, args[0]) catch |err| mapError(err),
        abi.Sys.epoll_ctl, abi.Sys.epoll_pwait, abi.Sys.epoll_pwait2 => epoll(proc, nr, args) catch |err| mapError(err),
        abi.Sys.eventfd2, abi.Sys.timerfd_create => create(proc, nr, args[0], args[1]) catch |err| mapError(err),
        abi.Sys.timerfd_gettime, abi.Sys.timerfd_settime => timer(proc, nr, args) catch |err| mapError(err),
        else => unreachable,
    };
}

fn create(proc: *Process, nr: u64, initial: u64, flags: u64) !i64 {
    const allowed: u64 = switch (nr) {
        abi.Sys.epoll_create1 => abi.O_CLOEXEC,
        abi.Sys.timerfd_create => abi.O_CLOEXEC | abi.O_NONBLOCK,
        else => abi.O_CLOEXEC | abi.O_NONBLOCK | abi.EFD_SEMAPHORE,
    };
    if (flags & ~allowed != 0) return error.InvalidArgument;
    if (nr == abi.Sys.timerfd_create and initial != abi.CLOCK_MONOTONIC and initial != abi.CLOCK_BOOTTIME and initial != abi.CLOCK_REALTIME)
        return error.InvalidArgument;
    const fd = try proc.fd_table.reserveFd();
    errdefer proc.fd_table.finishReservation(fd, null, false);
    const file = switch (nr) {
        abi.Sys.epoll_create1 => try EventPoll.create(heap.allocator()),
        abi.Sys.eventfd2 => try EventFile.counter(heap.allocator(), @truncate(initial), @intCast(flags)),
        else => try EventFile.timer(heap.allocator(), @intCast(flags)),
    };
    defer file.release();
    proc.fd_table.finishReservation(fd, file, flags & abi.O_CLOEXEC != 0);
    return fd;
}

const Output = struct {
    proc: *Process,
    address: u64,

    fn deliver(self: Output, index: usize, event: abi.EpollEvent) !void {
        const dst = self.address +| index * @sizeOf(abi.EpollEvent);
        try copy.writeUserValue(abi.EpollEvent, self.proc.address_space, dst, &event);
    }
};

fn epoll(proc: *Process, nr: u64, args: [6]u64) !i64 {
    const file = try proc.fd_table.getRetained(common.castFd(args[0]) orelse return error.BadFd);
    defer file.release();
    const set = EventPoll.fromFile(file) orelse return error.InvalidArgument;
    if (nr == abi.Sys.epoll_ctl) {
        const fd = common.castFd(args[2]) orelse return error.BadFd;
        const watched = try proc.fd_table.getRetained(fd);
        defer watched.release();
        const event: abi.EpollEvent = switch (args[1]) {
            abi.EPOLL_CTL_ADD, abi.EPOLL_CTL_MOD => try copy.readUserValue(abi.EpollEvent, proc.address_space, args[3]),
            abi.EPOLL_CTL_DEL => .{ .events = 0 },
            else => return error.InvalidArgument,
        };
        try set.control(@intCast(args[1]), fd, watched, event);
        return 0;
    }
    const max_events = args[2];
    if (max_events == 0 or max_events > std.math.maxInt(i32) / @sizeOf(abi.EpollEvent)) return error.InvalidArgument;
    const deadline = if (nr == abi.Sys.epoll_pwait2) try common.waitDeadline(proc, args[3]) else blk: {
        const ms: i32 = @bitCast(@as(u32, @truncate(args[3])));
        break :blk if (ms < 0) std.math.maxInt(u64) else time.uptimeUs() +| @as(u64, @intCast(ms)) * 1000;
    };
    try common.waitMask(proc, args[4], args[5]);
    const out = Output{ .proc = proc, .address = args[1] };
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        defer waiter.cancel();
        const can_wait = time.uptimeUs() < deadline;
        scheduler.currentThread().io_stats.scans +|= 1;
        const count = try set.scan(if (can_wait) &waiter else null, max_events, out, Output.deliver);
        if (count != 0 or !can_wait) return @intCast(count);
        try waiter.waitInterruptible(deadline);
    }
}

fn timer(proc: *Process, nr: u64, args: [6]u64) !i64 {
    const file = try proc.fd_table.getRetained(common.castFd(args[0]) orelse return error.BadFd);
    defer file.release();
    const source = EventFile.fromFile(file) orelse return error.InvalidArgument;
    const space = proc.address_space;
    if (nr == abi.Sys.timerfd_gettime) {
        const current = try source.getTimer();
        try copy.writeUserValue(abi.ItimerSpec, space, args[1], &current);
        return 0;
    }
    if (args[1] & ~@as(u64, abi.TFD_TIMER_ABSTIME | abi.TFD_TIMER_CANCEL_ON_SET) != 0) return error.InvalidArgument;
    const next = try copy.readUserValue(abi.ItimerSpec, space, args[2]);
    const old = try source.setTimer(next, args[1] & abi.TFD_TIMER_ABSTIME != 0);
    if (args[3] != 0) try copy.writeUserValue(abi.ItimerSpec, space, args[3], &old);
    return 0;
}

const Transfer = struct {
    proc: *Process,
    vectors: []const abi.IoVec,

    fn record(self: Transfer, comptime writing: bool, value: *u64) !void {
        const bytes = std.mem.asBytes(value);
        var used: usize = 0;
        for (self.vectors) |vec| {
            const n = @min(bytes.len - used, vec.iov_len);
            if (n == 0) continue;
            if (writing) {
                try copy.copyFromUser(self.proc.address_space, bytes[used..][0..n], vec.iov_base);
            } else try copy.copyToUser(self.proc.address_space, vec.iov_base, bytes[used..][0..n]);
            used += n;
            if (used == bytes.len) return;
        }
        return error.InvalidArgument;
    }

    fn deliver(self: Transfer, data: u64) !void {
        var value = data;
        try self.record(false, &value);
    }
};

/// Exchange exactly one 64-bit counter across a scalar or vector buffer.
pub fn transfer(proc: *Process, file: *FileObject, writing: bool, vectors: []const abi.IoVec) i64 {
    const source = EventFile.fromFile(file) orelse return neg(.EINVAL);
    var size: usize = 0;
    for (vectors) |vec| size +|= vec.iov_len;
    if (size < 8 or (writing and size != 8)) return neg(.EINVAL);
    const io = Transfer{ .proc = proc, .vectors = vectors };
    if (writing) {
        var value: u64 = undefined;
        io.record(true, &value) catch |err| return mapError(err);
        source.write(value) catch |err| return mapError(err);
    } else source.read(io, Transfer.deliver) catch |err| return mapError(err);
    return 8;
}
