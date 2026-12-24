//! Layer 3 pollable signal files. A shared atomic filter belongs to the
//! open description. Records always come from the calling thread and
//! process. The lifecycle lock protects queues, never usercopy or sleep.

const std = @import("std");
const abi = @import("cater_abi").posix;
const io_wait = @import("../core/sched/io_wait.zig");
const FileObject = @import("../fs/vfs/file_object.zig").FileObject;
const vnode = @import("../fs/vfs/vnode.zig");
const proc = @import("process.zig");
const signals = @import("signals.zig");
const lifecycle = proc.lifecycleLock;

/// A signalfd can be inherited or passed without retaining a process.
pub const SignalFile = struct {
    node: vnode.Vnode,
    allocator: std.mem.Allocator,
    nonblocking: std.atomic.Value(bool),
    mask: std.atomic.Value(u64),

    const ops = vnode.VnodeOps{
        .poll = poll,
        .poll_scope = scope,
        .nonblocking = mode,
        .stat = stat,
        .destroy = destroy,
    };

    /// Return a read-only description. Uncatchable signals are never eligible.
    pub fn create(allocator: std.mem.Allocator, mask: u64, flags: u32) !*FileObject {
        const self = try allocator.create(SignalFile);
        self.* = .{
            .node = vnode.Vnode.init(.anonymous, 0o600, &ops),
            .allocator = allocator,
            .nonblocking = .init(flags & abi.O_NONBLOCK != 0),
            .mask = .init(mask & ~abi.unmaskable),
        };
        defer self.node.release();
        return FileObject.create(allocator, &self.node, abi.O_RDONLY);
    }

    /// Borrow the source under a retained open file description.
    pub fn fromFile(file: *FileObject) ?*SignalFile {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// Reconfigure every alias and invalidate existing scans and blocked reads.
    pub fn replace(self: *SignalFile, mask: u64) void {
        self.mask.store(mask & ~abi.unmaskable, .release);
        io_wait.notifyEvents(self, abi.POLLIN);
    }

    fn mode(node: *vnode.Vnode) *std.atomic.Value(bool) {
        const self: *SignalFile = @fieldParentPtr("node", node);
        return &self.nonblocking;
    }

    // A child can read an inherited signal fd. Its parent registered an
    // epoll interest against a different process signal queue, however.
    fn scope() u64 {
        return if (proc.current()) |p| p.pid else 0;
    }

    fn poll(node: *vnode.Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self: *SignalFile = @fieldParentPtr("node", node);
        const p = proc.current() orelse return 0;
        if (waiter) |w| {
            w.watch(self);
            w.watch(&p.signals);
        }
        const guard = lifecycle().lock();
        defer lifecycle().unlock(guard);
        const pending = proc.currentTask().signals.queue.available() | p.signals.queue.available();
        return if (pending & self.mask.load(.acquire) != 0) abi.POLLIN else 0;
    }

    fn finish(p: *proc.Process, queue: *signals.Queue, event: signals.Event, success: bool) void {
        const guard = lifecycle().lock();
        if (success and queue.invalidated & abi.signalBit(event.sig) == 0) p.timers.delivered(event);
        queue.finish(event.sig, success);
        proc.signal.refreshLocked(p);
        lifecycle().unlock(guard);
        // A competing reader can now claim a rolled-back or subsequent
        // record, without mistaking the release for a new signal.
        io_wait.notifyEvents(&p.signals, 0);
    }

    /// Read one complete record. Only the first record of a batch can wait.
    pub fn read(self: *SignalFile, p: *proc.Process, first: bool, context: anytype, comptime deliver: anytype) !void {
        const local = &proc.currentTask().signals.queue;
        while (true) {
            var keys: [3]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(self);
            waiter.watch(&p.signals);
            defer waiter.cancel();
            const guard = lifecycle().lock();
            const mask = self.mask.load(.acquire);
            const queue = if (local.available() & mask != 0) local else &p.signals.queue;
            const event = queue.reserve(mask);
            if (event != null) proc.signal.refreshLocked(p);
            lifecycle().unlock(guard);
            if (event) |record| {
                var success = false;
                defer finish(p, queue, record, success);
                try deliver(context, record.descriptor());
                success = true;
                return;
            }
            if (!first or self.nonblocking.load(.monotonic)) return error.WouldBlock;
            try waiter.waitInterruptible(std.math.maxInt(u64));
        }
    }

    fn stat(node: *vnode.Vnode) vnode.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *vnode.Vnode) void {
        const self: *SignalFile = @fieldParentPtr("node", node);
        self.allocator.destroy(self);
    }
};
