//! Layer 3 log readers. Each /dev/kmsg open has one shared description
//! cursor. /proc/kmsg and syslog READ use a separate system cursor.
//! Copyout may fault while the reader mutex is held. Producers use only
//! the diagnostic lock and never acquire a reader mutex or wait for I/O.

const std = @import("std");
const p = @import("cater_abi").posix;
const k = @import("cater_abi").kmsg;
const log = @import("../../core/diagnostics/log.zig");
const history = @import("../../core/diagnostics/log_history.zig");
const io_wait = @import("../../core/sched/io_wait.zig");
const Mutex = @import("../../core/sched/mutex.zig").Mutex;
const slab = @import("../../memory/slab.zig");
const v = @import("vnode.zig");

var shared: Mutex = .{};

/// Called from a timer tick after releasing the run queue. Log producers
/// may already own locks ranked above the wait list when writing.
pub fn onTick() void {
    if (log.takeChange()) io_wait.notifyEvents(&shared, p.POLLIN);
}

/// Publish an application record after the entire input was copied.
pub fn submit(bytes: []const u8) !void {
    if (bytes.len == 0) return;
    try log.submit(bytes);
    io_wait.notifyEvents(&shared, p.POLLIN);
}

/// Read or read-and-clear the newest complete classic lines. Keep the
/// sampled upper bound even if more records arrive during a user fault.
pub fn snapshot(limit: usize, clear: bool, buf: *[k.record_limit]u8, context: anytype, comptime deliver: anytype) !usize {
    const window = log.select(limit);
    var sent: usize = 0;
    var seq = window.first;
    while (seq < window.end) : (seq += 1) {
        const len = (log.copyRecord(seq, false, buf) catch continue) orelse break;
        try deliver(context, buf[0..len]);
        sent += len;
    }
    if (clear) log.clear(window.end);
    return sent;
}

fn drain(size: usize, buf: *[k.record_limit]u8, context: anytype, comptime deliver: anytype) !usize {
    shared.lock();
    defer shared.unlock();
    var total: usize = 0;
    const end = log.stats().end;
    while (total < size) {
        var cursor: history.Cursor = undefined;
        const len = log.peek(&cursor, buf) orelse break;
        if (cursor.seq >= end) break;
        const pending = len - cursor.offset;
        if (total != 0 and pending > size - total) break;
        const count = @min(size - total, pending);
        deliver(context, buf[cursor.offset..][0..count]) catch |err| {
            if (total != 0) break;
            return err;
        };
        log.consume(cursor, count);
        total += count;
    }
    return total;
}

/// The shared classic stream permits a partial first record. A failed
/// delivery does not advance the cursor. Release the mutex before parking.
pub fn readShared(size: usize, nonblocking: bool, buf: *[k.record_limit]u8, context: anytype, comptime deliver: anytype) !usize {
    if (size == 0) return 0;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&shared);
        defer waiter.cancel();
        const count = try drain(size, buf, context, deliver);
        if (count != 0) return count;
        if (nonblocking) return error.WouldBlock;
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

/// Per-open state. The path reference supports reopening descriptor
/// links and resolving their names without retaining the file object.
pub const Stream = struct {
    node: v.Vnode,
    path: *v.Vnode,
    classic: bool,
    readable: bool,
    nonblocking: std.atomic.Value(bool),
    sequence: std.atomic.Value(u64),
    lock: Mutex = .{},

    const ops = v.VnodeOps{
        .open_instance = reopen,
        .nonblocking = mode,
        .parent = parent,
        .poll = poll,
        .stat = stat,
        .destroy = destroy,
    };

    /// Start an independent character device stream at the oldest record.
    pub fn device(path: *v.Vnode, flags: u32) v.VfsError!*v.Vnode {
        return create(path, flags, false);
    }

    /// Use the shared classic cursor for a read-only procfs open.
    pub fn procFile(path: *v.Vnode, flags: u32) v.VfsError!*v.Vnode {
        if (flags & (p.O_ACCMODE | p.O_TRUNC) != p.O_RDONLY) return error.ReadOnlyFs;
        return create(path, flags, true);
    }

    fn create(path: *v.Vnode, flags: u32, classic: bool) v.VfsError!*v.Vnode {
        const self = try slab.allocator().create(Stream);
        path.retain();
        self.* = .{
            .node = .{ .ino = path.ino, .kind = path.kind, .mode = path.mode, .ops = &ops },
            .path = path,
            .classic = classic,
            .readable = flags & p.O_ACCMODE != p.O_WRONLY,
            .nonblocking = .init(flags & p.O_NONBLOCK != 0),
            .sequence = .init(log.stats().first),
        };
        return &self.node;
    }

    fn reopen(node: *v.Vnode, flags: u32) v.VfsError!*v.Vnode {
        const self = from(node).?;
        return if (self.classic) procFile(self.path, flags) else device(self.path, flags);
    }

    /// Identify only streams created by this implementation.
    pub fn from(node: *v.Vnode) ?*Stream {
        if (node.ops != &ops) return null;
        return @fieldParentPtr("node", node);
    }

    fn mode(node: *v.Vnode) *std.atomic.Value(bool) {
        return &from(node).?.nonblocking;
    }

    fn parent(node: *v.Vnode, entry: ?*v.DirEntry) v.VfsError!*v.Vnode {
        const path = from(node).?.path;
        const up = path.ops.parent orelse return error.NotFound;
        return up(path, entry);
    }

    fn stat(node: *v.Vnode) v.NodeStat {
        const path = from(node).?.path;
        return path.ops.stat(path);
    }

    fn destroy(node: *v.Vnode) void {
        const self = from(node).?;
        self.path.release();
        slab.allocator().destroy(self);
    }

    fn poll(node: *v.Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self = from(node).?;
        if (!self.readable) return 0;
        if (waiter) |w| w.watch(&shared);
        const state = log.stats();
        if (self.classic) return if (state.unread == 0) 0 else p.POLLIN;
        const seq = self.sequence.load(.acquire);
        if (seq < state.first) return p.POLLIN | p.POLLERR | p.POLLPRI;
        return if (seq < state.end) p.POLLIN else 0;
    }

    /// Only a zero offset with SET, END or DATA is meaningful.
    pub fn seek(self: *Stream, delta: i64, whence: u32) !u64 {
        if (self.classic or !self.readable or delta != 0) return error.InvalidSeek;
        self.lock.lock();
        const state = log.stats();
        const seq = switch (whence) {
            p.SEEK_SET => state.first,
            p.SEEK_END => state.end,
            p.SEEK_DATA => state.cleared,
            else => {
                self.lock.unlock();
                return error.InvalidLogSeek;
            },
        };
        self.sequence.store(seq, .release);
        self.lock.unlock();
        io_wait.notifyEvents(&shared, 0);
        return 0;
    }

    fn attempt(self: *Stream, size: usize, buf: *[k.record_limit]u8, context: anytype, comptime deliver: anytype) !?usize {
        self.lock.lock();
        defer self.lock.unlock();
        const seq = self.sequence.load(.monotonic);
        const count = (log.copyRecord(seq, true, buf) catch {
            self.sequence.store(log.stats().first, .release);
            return error.Overrun;
        }) orelse return null;
        if (count > size) return error.InvalidArgument;
        try deliver(context, buf[0..count]);
        self.sequence.store(seq + 1, .release);
        return count;
    }

    /// One complete structured record per read or readv. A lagging reader
    /// sees EPIPE once and resumes at the oldest retained sequence.
    pub fn read(self: *Stream, size: usize, buf: *[k.record_limit]u8, context: anytype, comptime deliver: anytype) !usize {
        if (!self.readable) return error.BadFd;
        if (self.classic) return readShared(size, self.nonblocking.load(.monotonic), buf, context, deliver);
        if (size == 0) return 0;
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(&shared);
            defer waiter.cancel();
            if (try self.attempt(size, buf, context, deliver)) |n| return n;
            if (self.nonblocking.load(.monotonic)) return error.WouldBlock;
            try waiter.waitInterruptible(std.math.maxInt(u64));
        }
    }
};
