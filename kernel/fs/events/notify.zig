//! Layer 3 file notifications. A rank-4 registry serializes inode names,
//! watch lifetimes and event publication. Filesystems may enter under a
//! tree lock. Queue readers release the registry before copyout or sleep.
//! Only numeric identities cross the unlocked notification boundary.

const std = @import("std");
const p = @import("cater_abi").posix;
const n = @import("cater_abi").inotify;
const spin = @import("../../core/sync/spinlock.zig");
const io_wait = @import("../../core/sync/io_wait.zig");
const v = @import("../vfs/vnode.zig");
const File = @import("../vfs/file_object.zig").FileObject;
const state = @import("notify_state.zig");

/// Maximum simultaneously open queues across all file tables.
pub const instances = 32;
/// Maximum watches per open description.
pub const watches = 64;
/// Queue capacity excluding the dedicated overflow marker.
pub const events = 128;
/// Description table used by the procfs diagnostic.
pub const Snapshot = struct {
    entries: [watches]state.Watch = undefined,
    count: usize = 0,
    bytes: usize = 0,
};

var registry = spin.IrqSpinLock.init(.ipc_channel);
var clients: [instances]?*Instance = @splat(null);
var active = std.atomic.Value(usize).init(0);
var cookie: u32 = 0;

const Batch = struct {
    guard: spin.IrqGuard,
    wake: [instances]usize = @splat(0),

    fn begin() Batch {
        return .{ .guard = registry.lock() };
    }

    fn emit(self: *Batch, ino: u64, mask: u32, move: u32, name: []const u8, unlinked: bool) void {
        if (ino == 0) return;
        for (clients, 0..) |slot, i| {
            const client = slot orelse continue;
            const empty = client.queue.count == 0;
            client.queue.emit(ino, mask, move, name, unlinked);
            if (empty and client.queue.count != 0) self.wake[i] = @intFromPtr(client);
        }
    }

    fn finish(self: *Batch) void {
        registry.unlock(self.guard);
        for (self.wake) |key| if (key != 0) io_wait.notifyKeyEvents(key, p.POLLIN);
    }
};

fn directory(is_dir: bool) u32 {
    return if (is_dir) n.IN_ISDIR else 0;
}

/// Publish a new direct child after binding its name under the tree lock.
pub fn created(parent: u64, name: []const u8, is_dir: bool) void {
    if (active.load(.acquire) == 0) return;
    var batch = Batch.begin();
    defer batch.finish();
    batch.emit(parent, n.IN_CREATE | directory(is_dir), 0, name, false);
}

/// Send an open, close, data or timestamp event using the current name.
pub fn activity(node: *v.Vnode, mask: u32) void {
    const target = node.notify_target orelse return;
    if (active.load(.acquire) == 0) return;
    var batch = Batch.begin();
    defer batch.finish();
    const flags = mask | directory(node.kind == .directory);
    batch.emit(target.parent, flags, 0, target.name(), target.unlinked);
    batch.emit(node.ino, flags, 0, "", false);
}

/// Preserve old and new parent identities in a single publication. The
/// replacement inode can outlive its directory entry on ext volumes.
pub const Victim = struct {
    ino: u64,
    is_dir: bool,
    retained: ?*state.Target = null,
    linked: bool = false,
};

fn detach(batch: *Batch, victim: Victim) void {
    batch.emit(victim.ino, n.IN_ATTRIB | directory(victim.is_dir), 0, "", false);
    if (victim.linked) return;
    if (victim.retained) |target| target.unlinked = true;
    if (victim.retained == null) batch.emit(victim.ino, n.IN_DELETE_SELF, 0, "", false);
}

/// Select a surviving name when a hard link disappears. The caller owns
/// the namespace lock and readers of a target hold the registry lock.
pub fn rebind(target: *state.Target, parent: u64, name: []const u8) void {
    const guard = registry.lock();
    defer registry.unlock(guard);
    target.bind(parent, name);
}

/// Move events for both parents share one nonzero cookie across queues.
pub fn moved(target: *state.Target, ino: u64, is_dir: bool, from: u64, old: []const u8, to: u64, name: []const u8, victim: ?Victim) void {
    var batch = Batch.begin();
    defer batch.finish();
    target.bind(to, name);
    cookie +%= 1;
    if (cookie == 0) cookie = 1;
    const dir = directory(is_dir);
    batch.emit(from, n.IN_MOVED_FROM | dir, cookie, old, false);
    batch.emit(to, n.IN_MOVED_TO | dir, cookie, name, false);
    if (victim) |item| detach(&batch, item);
    batch.emit(ino, n.IN_MOVE_SELF, 0, "", false);
}

/// Report an unlink committed under the directory lock.
pub fn removed(parent: u64, name: []const u8, victim: Victim) void {
    var batch = Batch.begin();
    defer batch.finish();
    detach(&batch, victim);
    batch.emit(parent, n.IN_DELETE | directory(victim.is_dir), 0, name, false);
}

/// A retained inode finally lost its last reference after unlink.
pub fn retired(node: *v.Vnode) void {
    const target = node.notify_target orelse return;
    var batch = Batch.begin();
    defer batch.finish();
    if (target.unlinked) batch.emit(node.ino, n.IN_DELETE_SELF, 0, "", false);
}

/// One anonymous file. A reference to its FileObject protects the queue
/// during read, watch updates, epoll probing and descriptor inspection.
pub const Instance = struct {
    node: v.Vnode,
    allocator: std.mem.Allocator,
    nonblocking: std.atomic.Value(bool),
    index: usize,
    queue: state.State(watches, events),

    const ops = v.VnodeOps{
        .nonblocking = mode,
        .poll = poll,
        .stat = stat,
        .destroy = destroy,
    };

    /// Allocate before registration. Failure after registration goes
    /// through the same last-reference path as a normal close.
    pub fn create(allocator: std.mem.Allocator, flags: u32) !*File {
        const self = try allocator.create(Instance);
        self.node = v.Vnode.init(.anonymous, 0o600, &ops);
        self.allocator = allocator;
        self.nonblocking = .init(flags & p.O_NONBLOCK != 0);
        self.queue = .{};
        const guard = registry.lock();
        for (&clients, 0..) |*slot, i| {
            if (slot.* != null) continue;
            self.index = i;
            slot.* = self;
            _ = active.fetchAdd(1, .release);
            registry.unlock(guard);
            defer self.node.release();
            return File.create(allocator, &self.node, p.O_RDONLY);
        }
        registry.unlock(guard);
        allocator.destroy(self);
        return error.TooManyOpenFiles;
    }

    /// Test a retained descriptor before accessing its queue.
    pub fn fromFile(file: *File) ?*Instance {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// Install a watch without pinning the watched inode.
    pub fn add(self: *Instance, node: *v.Vnode, mask: u32) !i32 {
        if (mask & n.IN_ONLYDIR != 0 and node.kind != .directory) return error.NotADirectory;
        const target = node.notify_target orelse return error.WatchUnsupported;
        const guard = registry.lock();
        defer registry.unlock(guard);
        if (target.unlinked) return error.NotFound;
        return self.queue.add(node.ino, mask);
    }

    /// Retire the watch and publish a final IN_IGNORED.
    pub fn remove(self: *Instance, wd: i32) !void {
        const guard = registry.lock();
        const empty = self.queue.count == 0;
        self.queue.remove(wd) catch |err| {
            registry.unlock(guard);
            return err;
        };
        registry.unlock(guard);
        if (empty) io_wait.notifyEvents(self, p.POLLIN);
    }

    /// Report queued wire bytes including the record being copied.
    pub fn available(self: *Instance) usize {
        const guard = registry.lock();
        defer registry.unlock(guard);
        return self.queue.bytes;
    }

    /// Copy numeric fields without retaining any target or queue pointer.
    pub fn collect(self: *Instance, out: *Snapshot) void {
        const guard = registry.lock();
        defer registry.unlock(guard);
        const list = self.queue.active();
        out.count = list.len;
        out.bytes = self.queue.bytes;
        @memcpy(out.entries[0..list.len], list);
    }

    fn mode(node: *v.Vnode) *std.atomic.Value(bool) {
        const self: *Instance = @fieldParentPtr("node", node);
        return &self.nonblocking;
    }

    fn poll(node: *v.Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self: *Instance = @fieldParentPtr("node", node);
        if (waiter) |w| w.watch(self);
        return if (self.available() == 0) 0 else p.POLLIN;
    }

    /// Claim one whole record. Subsequent reads in a batch never sleep.
    pub fn read(self: *Instance, space: usize, first: bool, ctx: anytype, comptime deliver: anytype) !usize {
        var buf: [state.max_record]u8 = undefined;
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (first) waiter.watch(self);
            defer waiter.cancel();
            const guard = registry.lock();
            const size = self.queue.claim(buf[0..@min(space, buf.len)]) catch |err| {
                registry.unlock(guard);
                return err;
            };
            registry.unlock(guard);
            if (size) |used| {
                var accepted = false;
                defer {
                    const done = registry.lock();
                    self.queue.finish(accepted);
                    const more = self.queue.count != 0;
                    registry.unlock(done);
                    if (more) io_wait.notifyEvents(self, 0);
                }
                try deliver(ctx, buf[0..used]);
                accepted = true;
                return used;
            }
            if (!first or self.nonblocking.load(.monotonic)) return error.WouldBlock;
            try waiter.waitInterruptible(std.math.maxInt(u64));
        }
    }

    fn stat(node: *v.Vnode) v.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *v.Vnode) void {
        const self: *Instance = @fieldParentPtr("node", node);
        const guard = registry.lock();
        clients[self.index] = null;
        _ = active.fetchSub(1, .release);
        registry.unlock(guard);
        io_wait.notify(self);
        self.allocator.destroy(self);
    }
};
