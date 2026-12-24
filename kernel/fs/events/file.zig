//! Layer 3 anonymous counter and timer files. Open descriptions own the
//! object. A rank-3 lock serializes the state, with a reserved read across
//! unlocked usercopy. No spinlock spans callbacks, notifications or sleep.

const std = @import("std");
const abi = @import("cater_abi").posix;
const io_wait = @import("../../core/sched/io_wait.zig");
const time = @import("../../core/time.zig");
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;
const FileObject = @import("../vfs/file_object.zig").FileObject;
const vnode = @import("../vfs/vnode.zig");
const state = @import("state.zig");

const State = union(enum) {
    counter: state.Counter,
    timer: state.Timer,
};

fn now() u64 {
    return time.uptimeUs() *| 1000;
}

/// A Linux eventfd or timerfd shared across fork, dup and descriptor transfer.
pub const EventFile = struct {
    node: vnode.Vnode,
    allocator: std.mem.Allocator,
    lock: IrqSpinLock = IrqSpinLock.init(.object_handle),
    nonblocking: std.atomic.Value(bool),
    state: State,
    realtime: bool,
    reading: bool = false,
    revision: u64 = 0,

    const ops = vnode.VnodeOps{
        .nonblocking = mode,
        .poll = poll,
        .stat = stat,
        .destroy = destroy,
    };

    /// Distinguish eventfd and timerfd while reading the protected union.
    pub fn label(self: *EventFile) []const u8 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return if (self.state == .counter) "eventfd" else "timerfd";
    }

    fn create(allocator: std.mem.Allocator, initial: State, flags: u32, realtime: bool) !*FileObject {
        const self = try allocator.create(EventFile);
        self.* = .{
            .node = vnode.Vnode.init(.anonymous, 0o600, &ops),
            .allocator = allocator,
            .nonblocking = .init(flags & abi.O_NONBLOCK != 0),
            .state = initial,
            .realtime = realtime,
        };
        defer self.node.release();
        return FileObject.create(allocator, &self.node, abi.O_RDWR);
    }

    /// Create a counter with the initial 32-bit value and optional semaphore mode.
    pub fn counter(allocator: std.mem.Allocator, initial: u32, flags: u32) !*FileObject {
        return create(allocator, .{ .counter = .{ .value = initial, .semaphore = flags & abi.EFD_SEMAPHORE != 0 } }, flags, false);
    }

    /// Retain the clock selection across dup, fork and rearming.
    pub fn timer(allocator: std.mem.Allocator, flags: u32, realtime: bool) !*FileObject {
        return create(allocator, .{ .timer = .{} }, flags, realtime);
    }

    /// Borrow an event source for as long as the caller retains its file.
    pub fn fromFile(file: *FileObject) ?*EventFile {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// Return time until the next expiration without consuming pending ticks.
    pub fn getTimer(self: *EventFile) !abi.ItimerSpec {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (self.state != .timer) return error.InvalidArgument;
        return self.state.timer.current(now());
    }

    /// Replace the schedule and invalidate pending expirations atomically.
    pub fn setTimer(self: *EventFile, spec: abi.ItimerSpec, absolute: bool) !abi.ItimerSpec {
        const old = blk: {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            if (self.state != .timer) return error.InvalidArgument;
            const ns = now();
            const origin = if (self.realtime) time.epochUs() *| 1000 else 0;
            const next = try state.Timer.armAt(spec, absolute, ns, origin);
            const previous = self.state.timer.current(ns);
            self.state = .{ .timer = next };
            self.revision +%= 1;
            break :blk previous;
        };
        io_wait.notify(self);
        return old;
    }

    fn mode(node: *vnode.Vnode) *std.atomic.Value(bool) {
        const self: *EventFile = @fieldParentPtr("node", node);
        return &self.nonblocking;
    }

    fn sampleLocked(self: *EventFile, waiter: ?*io_wait.Waiter) u64 {
        if (self.reading) return 0;
        switch (self.state) {
            .counter => |c| return c.sample(),
            .timer => |t| {
                const ticks = t.expired(now());
                if (ticks == 0) {
                    if (waiter) |w| w.limit(t.deadline());
                }
                return ticks;
            },
        }
    }

    fn poll(node: *vnode.Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self: *EventFile = @fieldParentPtr("node", node);
        if (waiter) |w| w.watch(self);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        var ready: u16 = if (self.sampleLocked(waiter) != 0) abi.POLLIN else 0;
        if (self.state == .counter and self.state.counter.value < state.maximum) ready |= abi.POLLOUT;
        return ready;
    }

    /// Reserve the current value and commit only after a complete output copy.
    pub fn read(self: *EventFile, context: anytype, comptime deliver: anytype) !void {
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(self);
            defer waiter.cancel();
            const guard = self.lock.lock();
            const value = self.sampleLocked(&waiter);
            if (value != 0) {
                self.reading = true;
                const revision = self.revision;
                self.lock.unlock(guard);
                var success = false;
                defer self.finishRead(value, revision, success);
                try deliver(context, value);
                success = true;
                return;
            }
            self.lock.unlock(guard);
            if (self.nonblocking.load(.monotonic)) return error.WouldBlock;
            try waiter.waitInterruptible(std.math.maxInt(u64));
        }
    }

    fn finishRead(self: *EventFile, value: u64, revision: u64, success: bool) void {
        const guard = self.lock.lock();
        if (success and revision == self.revision) {
            switch (self.state) {
                .counter => |*c| c.value -= value,
                .timer => |*t| t.consume(value),
            }
        }
        self.reading = false;
        // A consumed timer can expire again before the next poll. Counter
        // reads only create writer credit, even in semaphore mode.
        const edges: u16 = if (!success) 0 else if (self.state == .timer) abi.POLLIN else abi.POLLOUT;
        self.lock.unlock(guard);
        io_wait.notifyEvents(self, edges);
    }

    /// Add one complete eventfd value. A saturated counter waits for credit.
    pub fn write(self: *EventFile, value: u64) !void {
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(self);
            defer waiter.cancel();
            const guard = self.lock.lock();
            if (self.state != .counter) {
                self.lock.unlock(guard);
                return error.InvalidArgument;
            }
            const result = self.state.counter.add(value);
            self.lock.unlock(guard);
            result catch |err| switch (err) {
                error.WouldBlock => {
                    if (self.nonblocking.load(.monotonic)) return err;
                    try waiter.waitInterruptible(std.math.maxInt(u64));
                    continue;
                },
                else => return err,
            };
            if (value != 0) io_wait.notifyEvents(self, abi.POLLIN);
            return;
        }
    }

    fn stat(node: *vnode.Vnode) vnode.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *vnode.Vnode) void {
        const self: *EventFile = @fieldParentPtr("node", node);
        io_wait.notify(self);
        self.allocator.destroy(self);
    }
};
