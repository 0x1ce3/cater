//! Layer 4 file watches, counters, timers, signals and poll sets retain an
//! open description for each operation. Record transfers use usercopy
//! outside descriptor table and event source locks.

const std = @import("std");
const abi = @import("cater_abi").posix;
const copy = @import("../../memory/usercopy.zig");
const heap = @import("../../memory/slab.zig");
const Process = @import("../../process/process.zig").Process;
const FileObject = @import("../../fs/vfs/file_object.zig").FileObject;
const SignalFile = @import("../../process/signal_file.zig").SignalFile;
const EventPoll = @import("../../fs/events/poll.zig").EventPoll;
const time = @import("../../core/time.zig");
const scheduler = @import("../../core/sched/scheduler.zig");
const io_wait = @import("../../core/sync/io_wait.zig");
const notify = @import("../../fs/events/notify.zig");
const logs = @import("../../fs/vfs/log_stream.zig");
const log = @import("../../core/diagnostics/log.zig");
const k = @import("cater_abi").kmsg;
const EventFile = @import("../../fs/events/file.zig").EventFile;
const common = @import("common.zig");
const neg = abi.negErrno;
const mapError = common.mapError;

/// Dispatch Linux watches, counters, timers, signals and polls.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        abi.Sys.syslog => syslog(proc, args) catch |err| mapError(err),
        abi.Sys.inotify_init1 => create(proc, nr, 0, args[0]) catch |err| mapError(err),
        abi.Sys.inotify_add_watch, abi.Sys.inotify_rm_watch => watch(proc, nr, args) catch |err| mapError(err),
        abi.Sys.signalfd4 => signalFd(proc, args) catch |err| mapError(err),
        abi.Sys.epoll_create1 => create(proc, nr, 0, args[0]) catch |err| mapError(err),
        abi.Sys.epoll_ctl, abi.Sys.epoll_pwait, abi.Sys.epoll_pwait2 => epoll(proc, nr, args) catch |err| mapError(err),
        abi.Sys.eventfd2, abi.Sys.timerfd_create => create(proc, nr, args[0], args[1]) catch |err| mapError(err),
        abi.Sys.timerfd_gettime, abi.Sys.timerfd_settime => timer(proc, nr, args) catch |err| mapError(err),
        else => unreachable,
    };
}

fn watch(proc: *Process, nr: u64, args: [6]u64) !i64 {
    const fd = common.castFd(args[0]) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    const client = notify.Instance.fromNode(file.vnode) orelse return error.InvalidArgument;
    if (nr == abi.Sys.inotify_rm_watch) {
        try client.remove(@bitCast(@as(u32, @truncate(args[1]))));
        return 0;
    }
    const mask: u32 = @truncate(args[2]);
    try @import("../../fs/events/notify_state.zig").validate(mask);
    var path_buf: [256]u8 = undefined;
    const path = try copy.copyStringFromUser(proc.image.space, args[1], &path_buf);
    if (path.len == 0) return error.NotFound;
    const cwd = proc.retainCwd();
    defer if (cwd) |dir| dir.release();
    const follow = mask & @import("cater_abi").inotify.IN_DONT_FOLLOW == 0;
    const node = try @import("../../fs/vfs/mount.zig").resolveFinal(cwd, path, follow);
    defer node.release();
    return try client.add(node, mask);
}

fn signalFd(proc: *Process, args: [6]u64) !i64 {
    if (args[2] != @sizeOf(u64) or args[3] & ~@as(u64, abi.O_CLOEXEC | abi.O_NONBLOCK) != 0)
        return error.InvalidArgument;
    const mask = try copy.readUserValue(u64, proc.image.space, args[1]);
    if (args[0] == std.math.maxInt(u64) or args[0] == std.math.maxInt(u32)) {
        const fd = try proc.fd_table.reserveFd();
        errdefer proc.fd_table.finishReservation(fd, null, false);
        const file = try SignalFile.create(heap.allocator(), mask, @intCast(args[3]));
        defer file.release();
        proc.fd_table.finishReservation(fd, file, args[3] & abi.O_CLOEXEC != 0);
        return fd;
    }
    const fd = common.castFd(args[0]) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    const source = SignalFile.fromFile(file) orelse return error.InvalidArgument;
    source.replace(mask);
    return fd;
}

fn create(proc: *Process, nr: u64, initial: u64, flags: u64) !i64 {
    const allowed: u64 = switch (nr) {
        abi.Sys.epoll_create1 => abi.O_CLOEXEC,
        abi.Sys.inotify_init1, abi.Sys.timerfd_create => abi.O_CLOEXEC | abi.O_NONBLOCK,
        else => abi.O_CLOEXEC | abi.O_NONBLOCK | abi.EFD_SEMAPHORE,
    };
    if (flags & ~allowed != 0) return error.InvalidArgument;
    if (nr == abi.Sys.timerfd_create and initial != abi.CLOCK_MONOTONIC and initial != abi.CLOCK_BOOTTIME and initial != abi.CLOCK_REALTIME)
        return error.InvalidArgument;
    const fd = try proc.fd_table.reserveFd();
    errdefer proc.fd_table.finishReservation(fd, null, false);
    const file = switch (nr) {
        abi.Sys.inotify_init1 => blk: {
            const node = try notify.Instance.createNode(heap.allocator(), @intCast(flags));
            defer node.release();
            break :blk try FileObject.create(heap.allocator(), node, abi.O_RDONLY);
        },
        abi.Sys.epoll_create1 => try EventPoll.create(heap.allocator()),
        abi.Sys.eventfd2 => try EventFile.counter(heap.allocator(), @truncate(initial), @intCast(flags)),
        else => try EventFile.timer(heap.allocator(), @intCast(flags), initial == abi.CLOCK_REALTIME),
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
        try copy.writeUserValue(abi.EpollEvent, self.proc.image.space, dst, &event);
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
            abi.EPOLL_CTL_ADD, abi.EPOLL_CTL_MOD => try copy.readUserValue(abi.EpollEvent, proc.image.space, args[3]),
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
    const space = proc.image.space;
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

// Keep a single cursor across consecutive records. No staging buffer or
// vector-sized kernel allocation is needed for a large readv.
const Transfer = struct {
    proc: *Process,
    vectors: []const abi.IoVec,
    offset: usize = 0,

    fn record(self: *Transfer, comptime writing: bool, bytes: []u8) !void {
        var used: usize = 0;
        while (self.vectors.len != 0) {
            const vec = self.vectors[0];
            const n = @min(bytes.len - used, vec.iov_len - self.offset);
            if (n != 0) {
                const address = vec.iov_base +| self.offset;
                if (writing) {
                    try copy.copyFromUser(self.proc.image.space, bytes[used..][0..n], address);
                } else try copy.copyToUser(self.proc.image.space, address, bytes[used..][0..n]);
                used += n;
                self.offset += n;
            }
            if (self.offset == vec.iov_len) {
                self.vectors = self.vectors[1..];
                self.offset = 0;
            }
            if (used == bytes.len) return;
        }
        return error.InvalidArgument;
    }

    fn deliver(self: *Transfer, data: anytype) !void {
        var value = data;
        try self.record(false, std.mem.asBytes(&value));
    }

    fn deliverBytes(self: *Transfer, data: []u8) !void {
        try self.record(false, data);
    }

    fn notifications(self: *Transfer, source: *notify.Instance, size: usize) i64 {
        var total: usize = 0;
        for (0..notify.events + 1) |_| {
            if (total == size) break;
            const used = source.read(size - total, total == 0, self, deliverBytes) catch |err| {
                if (total == 0) return mapError(err);
                break;
            };
            total += used;
        }
        return @intCast(total);
    }

    fn signals(self: *Transfer, source: *SignalFile, size: usize) i64 {
        const stride = @sizeOf(abi.SignalFdInfo);
        if (size < stride) return neg(.EINVAL);
        // A stream of new arrivals must not keep a single syscall running
        // forever. This bound covers both full pending queues in one read.
        const maximum = @min(128, size / stride);
        var n: usize = 0;
        while (n < maximum) : (n += 1) {
            source.read(self.proc, n == 0, self, deliver) catch |err| {
                if (n == 0) return mapError(err);
                break;
            };
        }
        return @intCast(n * stride);
    }
};

fn syslog(proc: *Process, args: [6]u64) !i64 {
    const code: u32 = @truncate(args[0]);
    if (code > @backingInt(k.Action.size_buffer)) return error.InvalidArgument;
    const op: k.Action = @fromBackingInt(code);
    const value: u32 = @truncate(args[2]);
    switch (op) {
        .open, .close => return 0,
        .size_buffer => return log.capacity,
        .size_unread => return @intCast(log.stats().unread),
        .clear => log.clear(log.stats().end),
        .console_on, .console_off, .console_level => try log.console(op, value),
        .read, .read_all, .read_clear => {
            if (value > std.math.maxInt(i32) or args[1] == 0) return error.InvalidArgument;
            if (value == 0) return 0;
            const vectors = [_]abi.IoVec{.{ .iov_base = args[1], .iov_len = value }};
            var io = Transfer{ .proc = proc, .vectors = &vectors };
            const buf = (try proc.ioBuffer())[0..k.record_limit];
            if (op == .read) return @intCast(try logs.readShared(value, false, buf, &io, Transfer.deliverBytes));
            return @intCast(try logs.snapshot(value, op == .read_clear, buf, &io, Transfer.deliverBytes));
        },
    }
    return 0;
}

/// Check log device and procfs streams before generic byte I/O.
pub fn hasRecords(file: *FileObject) bool {
    return file.vnode.kind == .anonymous or logs.Stream.from(file.vnode) != null;
}

fn logTransfer(io: *Transfer, file: *FileObject, stream: *logs.Stream, writing: bool, size: usize) !i64 {
    const buf = (try io.proc.ioBuffer())[0..k.record_limit];
    if (writing) {
        if (file.flags & abi.O_ACCMODE == abi.O_RDONLY) return error.BadFd;
        if (size > k.text_limit) return error.InvalidArgument;
        try io.record(true, buf[0..size]);
        try logs.submit(buf[0..size]);
        return @intCast(size);
    }
    return @intCast(try stream.read(size, buf, io, Transfer.deliverBytes));
}

/// Exchange event records across a scalar or vector buffer.
pub fn transfer(proc: *Process, file: *FileObject, writing: bool, vectors: []const abi.IoVec) i64 {
    var size: usize = 0;
    for (vectors) |vec| size +|= vec.iov_len;
    var io = Transfer{ .proc = proc, .vectors = vectors };
    if (logs.Stream.from(file.vnode)) |stream| return logTransfer(&io, file, stream, writing, size) catch |err| mapError(err);
    if (notify.Instance.fromNode(file.vnode)) |source| {
        if (writing) return neg(.EBADF);
        return io.notifications(source, size);
    }
    if (SignalFile.fromFile(file)) |source| {
        if (writing) return neg(.EBADF);
        return io.signals(source, size);
    }
    const source = EventFile.fromFile(file) orelse return neg(.EINVAL);
    if (size < 8 or (writing and size != 8)) return neg(.EINVAL);
    if (writing) {
        var value: u64 = undefined;
        io.record(true, std.mem.asBytes(&value)) catch |err| return mapError(err);
        source.write(value) catch |err| return mapError(err);
    } else source.read(&io, Transfer.deliver) catch |err| return mapError(err);
    return 8;
}
