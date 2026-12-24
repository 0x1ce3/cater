//! Layer 3 epoll descriptions. A single rank-3 registry lock serializes
//! weak links, nested sets and delivery claims. Promote the file under
//! that lock, then poll and copy outside it. Only the I/O wait lock touches
//! a registered observer's transport keys. No interest owns its target.

const std = @import("std");
const abi = @import("cater_abi").posix;
const io_wait = @import("../../core/sync/io_wait.zig");
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;
const FileObject = @import("../vfs/file_object.zig").FileObject;
const vnode = @import("../vfs/vnode.zig");
const Event = abi.EpollEvent;
const limit = 64;
var registry = IrqSpinLock.init(.object_handle);

const Watch = struct {
    owner: *EventPoll,
    slot: usize,
    file: *FileObject,
    fd: u32,
    scope: u64,
    incoming: std.DoublyLinkedList.Node = .{},
    observer: io_wait.Observer = .{},
    token: u64,
    event: Event,
    delivered: u16 = 0,
    disabled: bool = false,
    copying: bool = false,

    fn removeLocked(self: *Watch) void {
        const owner = self.owner;
        if (EventPoll.fromFile(self.file)) |child| {
            child.parents -= 1;
            owner.children -= 1;
        }
        self.file.observers.remove(&self.incoming);
        owner.entries[self.slot] = null;
        self.observer.cancel();
        owner.allocator.destroy(self);
    }
};

/// Remove all incoming links before the last file release frees its vnode.
/// A scanner retaining the file defers final release until after its copy.
pub fn detach(file: *FileObject) void {
    const guard = registry.lock();
    defer registry.unlock(guard);
    while (file.observers.first) |node| {
        const watch: *Watch = @fieldParentPtr("incoming", node);
        const owner = watch.owner;
        watch.removeLocked();
        io_wait.notifyEvents(owner, 0);
    }
}

const Sample = struct {
    file: *FileObject,
    token: u64,
};

/// A pollable set of weak (file description, descriptor number) pairs.
pub const EventPoll = struct {
    node: vnode.Vnode,
    allocator: std.mem.Allocator,
    entries: [limit]?*Watch = @splat(null),
    cursor: usize = 0,
    sequence: u64 = 0,
    parents: usize = 0,
    children: usize = 0,

    const ops = vnode.VnodeOps{ .poll = poll, .stat = stat, .destroy = destroy };

    /// Open an empty set, ready for publication into a reserved fd slot.
    pub fn create(allocator: std.mem.Allocator) !*FileObject {
        const self = try allocator.create(EventPoll);
        self.* = .{ .node = vnode.Vnode.init(.anonymous, 0o600, &ops), .allocator = allocator };
        defer self.node.release();
        return FileObject.create(allocator, &self.node, abi.O_RDWR);
    }

    /// Borrow the set while holding its file or the registry lock.
    pub fn fromFile(file: *FileObject) ?*EventPoll {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    fn nextToken(self: *EventPoll) u64 {
        self.sequence +%= 1;
        return self.sequence;
    }

    /// Modify a set without consuming the caller's references to either file.
    pub fn control(self: *EventPoll, op: u32, fd: u32, file: *FileObject, event: Event) !void {
        if (file.vnode.ops.poll == null) return error.NotPollable;
        if (fromFile(file) == self) return error.InvalidArgument;
        if (op != abi.EPOLL_CTL_ADD and op != abi.EPOLL_CTL_MOD and op != abi.EPOLL_CTL_DEL) return error.InvalidArgument;
        if (op != abi.EPOLL_CTL_DEL and event.events & ~@as(u32, abi.EPOLLONESHOT | abi.EPOLLET | 0xffff) != 0)
            return error.InvalidArgument;
        const scope = if (file.vnode.ops.poll_scope) |id| id() else 0;
        const allocated = if (op == abi.EPOLL_CTL_ADD) try self.allocator.create(Watch) else null;
        errdefer if (allocated) |w| self.allocator.destroy(w);
        {
            const guard = registry.lock();
            defer registry.unlock(guard);
            var vacant: ?usize = null;
            for (self.entries, 0..) |entry, slot| {
                const w = entry orelse {
                    if (vacant == null) vacant = slot;
                    continue;
                };
                if (w.fd != fd or w.file != file) continue;
                switch (op) {
                    abi.EPOLL_CTL_ADD => return error.AlreadyExists,
                    abi.EPOLL_CTL_DEL => w.removeLocked(),
                    else => {
                        w.token = self.nextToken();
                        w.disabled = false;
                        w.copying = false;
                        w.delivered = 0;
                        w.event = event;
                    },
                }
                break;
            } else {
                const w = allocated orelse return error.NotFound;
                const slot = vacant orelse return error.NoSpace;
                // One outer set may watch multiple inner sets. This also
                // bounds stack usage when ppoll recursively probes a set.
                if (fromFile(file)) |child| {
                    if (self.parents != 0 or child.children != 0) return error.DescriptorCycle;
                    self.children += 1;
                    child.parents += 1;
                }
                w.* = .{ .owner = self, .slot = slot, .fd = fd, .file = file, .scope = scope, .token = self.nextToken(), .event = event };
                self.entries[slot] = w;
                file.observers.append(&w.incoming);
            }
        }
        io_wait.notify(self);
    }

    fn snapshot(self: *EventPoll, slot: usize) ?Sample {
        const guard = registry.lock();
        defer registry.unlock(guard);
        const w = self.entries[slot] orelse return null;
        if (w.disabled or w.copying) return null;
        // A process-local source such as signalfd may be readable by a
        // child without changing the queue observed by its parent's set.
        if (w.file.vnode.ops.poll_scope) |id| if (w.scope != id()) return null;
        if (!w.file.header.tryRetain()) return null;
        return .{ .file = w.file, .token = w.token };
    }

    fn match(self: *EventPoll, slot: usize, token: u64) ?*Watch {
        const w = self.entries[slot] orelse return null;
        return if (w.token == token) w else null;
    }

    fn inspect(self: *EventPoll, slot: usize, waiter: ?*io_wait.Waiter, index: usize, context: anytype, comptime deliver: anytype) !bool {
        const sample = self.snapshot(slot) orelse return false;
        defer sample.file.release();
        const node = sample.file.vnode;
        const event = blk: {
            var keys: [2]usize = undefined;
            var probe = io_wait.Waiter{ .keys = &keys };
            defer probe.cancel();
            const ready = node.ops.poll.?(node, &probe);
            const guard = registry.lock();
            defer registry.unlock(guard);
            const w = self.match(slot, sample.token) orelse return false;
            if (w.copying or w.disabled) return false;
            const changes = w.observer.update(self, &probe);
            const mask = @as(u16, @truncate(w.event.events)) | abi.POLLERR | abi.POLLHUP;
            if (mask & abi.POLLIN != 0) {
                if (waiter) |outer| outer.limit(probe.wake_at);
            }
            const bits = ready & mask;
            w.delivered &= bits & ~changes;
            if (bits == 0 or (w.event.events & abi.EPOLLET != 0 and bits & ~w.delivered == 0)) return false;
            if (@TypeOf(deliver) == @TypeOf(null)) return true;
            w.copying = true;
            break :blk Event{ .events = bits, .data = w.event.data };
        };
        if (@TypeOf(deliver) != @TypeOf(null)) {
            var success = false;
            defer self.finish(slot, sample.token, @intCast(event.events), success);
            try deliver(context, index, event);
            success = true;
        }
        return true;
    }

    fn finish(self: *EventPoll, slot: usize, token: u64, bits: u16, success: bool) void {
        const guard = registry.lock();
        defer registry.unlock(guard);
        // A delivered record advances fairness even if a simultaneous
        // change replaced its subscription while the copy was unlocked.
        if (success) self.cursor = (slot + 1) % limit;
        const w = self.match(slot, token) orelse return;
        w.copying = false;
        w.token = self.nextToken();
        if (success) {
            w.delivered = bits;
            if (w.event.events & abi.EPOLLONESHOT != 0) {
                w.disabled = true;
                w.observer.cancel();
            }
        }
        // Other waiters may have skipped this entry during usercopy.
        io_wait.notifyEvents(self, 0);
    }

    /// Scan once in round-robin order. A null delivery previews readiness
    /// for poll without consuming an edge or disabling a one-shot watch.
    pub fn scan(self: *EventPoll, waiter: ?*io_wait.Waiter, maximum: usize, context: anytype, comptime deliver: anytype) !usize {
        if (waiter) |w| w.watch(self);
        const guard = registry.lock();
        const start = self.cursor;
        registry.unlock(guard);
        var count: usize = 0;
        for (0..limit) |offset| {
            const slot = (start + offset) % limit;
            const found = self.inspect(slot, waiter, count, context, deliver) catch |err| {
                if (count != 0) return count;
                return err;
            };
            if (found) {
                count += 1;
                if (count == maximum) break;
            }
        }
        return count;
    }

    fn poll(node: *vnode.Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self: *EventPoll = @fieldParentPtr("node", node);
        const count = self.scan(waiter, 1, {}, null) catch unreachable;
        return if (count != 0) abi.POLLIN else 0;
    }

    fn stat(node: *vnode.Vnode) vnode.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *vnode.Vnode) void {
        const self: *EventPoll = @fieldParentPtr("node", node);
        const guard = registry.lock();
        for (self.entries) |entry| if (entry) |w| w.removeLocked();
        registry.unlock(guard);
        self.allocator.destroy(self);
    }
};
