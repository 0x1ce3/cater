//! Layer 3 anonymous POSIX byte-stream pipe (`pipe2`).
//!
//! Exposes a connected `(read_file, write_file)` pair of `FileObject`s backed by
//! a resizable circular buffer. Subscribe before taking the rank-4 ring lock and
//! notify after releasing it to avoid both missed wakes and lock inversion.

const io_wait = @import("../../core/sched/io_wait.zig");
const std = @import("std");
const mem = std.mem;
const storage = @import("pipe_buffer.zig");
const spinlock = @import("../../core/sync/spinlock.zig");
const posix_abi = @import("cater_abi").posix;
const vnode_mod = @import("vnode.zig");
const file_object = @import("file_object.zig");

const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const NodeStat = vnode_mod.NodeStat;
const FileObject = file_object.FileObject;

/// Connected read/write `FileObject` pair returned by `createPair`.
pub const PipePair = struct {
    read_file: *FileObject,
    write_file: *FileObject,
};

const PipeShared = struct {
    allocator: mem.Allocator,
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.ipc_channel),
    ring: storage.Buffer,
    readers_open: u32 = 1,
    writers_open: u32 = 1,
};

const PipeEndNode = struct {
    vnode: Vnode,
    shared: *PipeShared,
    is_write_end: bool,
    nonblocking: std.atomic.Value(bool),

    fn fromVnode(v: *Vnode) *PipeEndNode {
        return @fieldParentPtr("vnode", v);
    }
};

const pipe_vnode_ops = VnodeOps{
    .read = pipeRead,
    .poll = pipePoll,
    .nonblocking = pipeNonblocking,
    .write = pipeWrite,
    .offer = offer,
    .stat = pipeStat,
    .destroy = pipeDestroy,
};

/// Allocates a connected anonymous pipe pair (`O_RDONLY` reader + `O_WRONLY` writer).
pub fn createPair(allocator: mem.Allocator, extra_flags: u32) error{OutOfMemory}!PipePair {
    const shared = try allocator.create(PipeShared);
    errdefer allocator.destroy(shared);
    const area = try allocator.alloc(u8, storage.minimum);
    errdefer allocator.free(area);
    shared.* = .{ .allocator = allocator, .ring = .{ .storage = area } };

    const r_node = try allocator.create(PipeEndNode);
    errdefer allocator.destroy(r_node);
    const w_node = try allocator.create(PipeEndNode);
    errdefer allocator.destroy(w_node);

    r_node.* = .{
        .vnode = Vnode.init(.fifo, 0o600, &pipe_vnode_ops),
        .shared = shared,
        .nonblocking = .init(extra_flags & posix_abi.O_NONBLOCK != 0),
        .is_write_end = false,
    };
    w_node.* = .{
        .vnode = Vnode.init(.fifo, 0o600, &pipe_vnode_ops),
        .shared = shared,
        .nonblocking = .init(extra_flags & posix_abi.O_NONBLOCK != 0),
        .is_write_end = true,
    };

    // The two directions have distinct operations but identify one pipe.
    w_node.vnode.ino = r_node.vnode.ino;

    // Keep the initial vnode references until both descriptions exist.
    // On failure, unwinding a file cannot invoke pipeDestroy a second time.
    const read_file = try FileObject.create(allocator, &r_node.vnode, posix_abi.O_RDONLY);
    errdefer read_file.release();
    const write_file = try FileObject.create(allocator, &w_node.vnode, posix_abi.O_WRONLY);
    r_node.vnode.release();
    w_node.vnode.release();

    return .{
        .read_file = read_file,
        .write_file = write_file,
    };
}

fn pipeNonblocking(v: *Vnode) *std.atomic.Value(bool) {
    return &PipeEndNode.fromVnode(v).nonblocking;
}

fn pipePoll(v: *Vnode, waiter: ?*io_wait.Waiter) u16 {
    const end = PipeEndNode.fromVnode(v);
    const shared = end.shared;
    if (waiter) |w| w.watch(shared);
    const guard = shared.lock.lock();
    defer shared.lock.unlock(guard);
    if (end.is_write_end) {
        if (shared.readers_open == 0) return posix_abi.POLLERR;
        return if (shared.ring.space() == 0) 0 else posix_abi.POLLOUT;
    }
    var ready: u16 = if (shared.ring.len == 0) 0 else posix_abi.POLLIN;
    if (shared.writers_open == 0) ready |= posix_abi.POLLHUP;
    return ready;
}

/// A retained endpoint pins both the shared ring and this reservation.
/// Early return releases the bytes without consuming any of them.
pub const Prefix = struct {
    shared: *PipeShared,
    bytes: []const u8,
    accepted: usize = 0,

    /// Release the reservation and report a new writable edge only when
    /// the queue had been full. Short atomic writers still need a rescan.
    pub fn finish(self: Prefix) void {
        const shared = self.shared;
        const guard = shared.lock.lock();
        const was_full = shared.ring.space() == 0;
        std.debug.assert(self.bytes.len == shared.ring.claimed);
        shared.ring.finish(self.accepted);
        shared.lock.unlock(guard);
        io_wait.notifyEvents(shared, if (was_full and self.accepted != 0) posix_abi.POLLOUT else 0);
    }
};

/// Wait for a prefix without holding any destination locks. A writer may
/// append while delivery, usercopy or a filesystem write is in progress.
pub fn borrow(node: *Vnode, buf: []u8, no_wait: bool) VfsError!?Prefix {
    if (node.ops != &pipe_vnode_ops) return error.NotSupported;
    const end = PipeEndNode.fromVnode(node);
    if (end.is_write_end) return error.PermissionDenied;
    if (buf.len == 0) return null;
    const shared = end.shared;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(shared);
        defer waiter.cancel();
        const guard = shared.lock.lock();
        const n = shared.ring.claim(buf);
        const eof = shared.ring.len == 0 and shared.writers_open == 0;
        shared.lock.unlock(guard);
        if (n != 0) return .{ .shared = shared, .bytes = buf[0..n] };
        if (eof) return null;
        if (no_wait or end.nonblocking.load(.monotonic)) return error.WouldBlock;
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

fn pipeRead(v: *Vnode, _: u64, buf: []u8) VfsError!usize {
    var prefix = try borrow(v, buf, false) orelse return 0;
    defer prefix.finish();
    prefix.accepted = prefix.bytes.len;
    return prefix.accepted;
}

/// Wait for writable space before borrowing a source. Concurrent writers
/// can use the space first, so the actual append still checks the limit.
pub fn writable(node: *Vnode, minimum: usize, no_wait: bool) VfsError!usize {
    if (node.ops != &pipe_vnode_ops) return error.NotSupported;
    const end = PipeEndNode.fromVnode(node);
    if (!end.is_write_end) return error.PermissionDenied;
    const shared = end.shared;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(shared);
        defer waiter.cancel();
        const guard = shared.lock.lock();
        const closed = shared.readers_open == 0;
        const room = shared.ring.space();
        shared.lock.unlock(guard);
        if (closed) return error.BrokenPipe;
        if (room >= minimum) return room;
        if (no_wait or end.nonblocking.load(.monotonic)) return error.WouldBlock;
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

/// Commit one chunk without waiting. Callers holding a source reservation
/// release it before retrying. An atomic submission never publishes a prefix.
pub fn offer(node: *Vnode, data: []const u8, atomic: bool) VfsError!usize {
    if (node.ops != &pipe_vnode_ops) return error.NotSupported;
    const end = PipeEndNode.fromVnode(node);
    if (!end.is_write_end) return error.PermissionDenied;
    if (data.len == 0) return 0;
    const shared = end.shared;
    const guard = shared.lock.lock();
    if (shared.readers_open == 0) {
        shared.lock.unlock(guard);
        return error.BrokenPipe;
    }
    const empty = shared.ring.len == 0;
    const n = shared.ring.append(data, atomic);
    shared.lock.unlock(guard);
    if (n == 0) return error.WouldBlock;
    if (empty) io_wait.notifyEvents(shared, posix_abi.POLLIN);
    return n;
}

/// Transfer one prefix. POSIX writes up to PIPE_BUF are indivisible, but
/// splice may accept less than requested even when a full page was offered.
pub fn submit(node: *Vnode, data: []const u8, atomic: bool, no_wait: bool) VfsError!usize {
    if (atomic and data.len > storage.minimum) return error.NotSupported;
    while (true) {
        return offer(node, data, atomic) catch |err| {
            if (err != error.WouldBlock) return err;
            _ = try writable(node, if (atomic) data.len else 1, no_wait);
            continue;
        };
    }
}

fn pipeWrite(v: *Vnode, _: u64, data: []const u8) VfsError!usize {
    return submit(v, data, data.len <= storage.minimum, false);
}

/// Preserve a single source claim across exactly one nonblocking append.
/// No pair of rank-4 locks is held and backpressure never pins input.
pub fn forward(src: *Vnode, dst: *Vnode, buf: []u8, duplicate: bool, no_wait: bool) VfsError!usize {
    if (src.ino == dst.ino) return error.NotSupported;
    while (true) {
        var prefix = try borrow(src, buf, no_wait) orelse return 0;
        const n = offer(dst, prefix.bytes, false) catch |err| {
            prefix.finish();
            if (err != error.WouldBlock) return err;
            _ = try writable(dst, 1, no_wait);
            continue;
        };
        if (!duplicate) prefix.accepted = n;
        prefix.finish();
        return n;
    }
}

/// Query or resize an anonymous pipe through either retained end. Allocate
/// outside the lock. A racing producer may make shrink fail at commit.
pub fn capacity(node: *Vnode, request: ?u64) !usize {
    if (node.ops != &pipe_vnode_ops) return error.NotPipe;
    const shared = PipeEndNode.fromVnode(node).shared;
    const bytes = if (request) |n| try storage.rounded(n) else null;
    {
        const guard = shared.lock.lock();
        defer shared.lock.unlock(guard);
        const current = shared.ring.storage.len;
        if (bytes == null or current == bytes.?) return current;
        if (bytes.? < shared.ring.len) return error.Busy;
    }
    const area = try shared.allocator.alloc(u8, bytes.?);
    errdefer shared.allocator.free(area);
    const guard = shared.lock.lock();
    const full = shared.ring.space() == 0;
    const old = shared.ring.replace(area) catch |err| {
        shared.lock.unlock(guard);
        return err;
    };
    const ready = full and shared.ring.space() != 0;
    shared.lock.unlock(guard);
    shared.allocator.free(old);
    io_wait.notifyEvents(shared, if (ready) posix_abi.POLLOUT else 0);
    return area.len;
}

/// The two values must come from one ring state across a concurrent resize.
pub const Snapshot = struct {
    bytes: usize,
    capacity: usize,
};

/// Report the logical occupancy including any reserved input prefix.
pub fn snapshot(v: *Vnode) ?Snapshot {
    if (v.ops != &pipe_vnode_ops) return null;
    const shared = PipeEndNode.fromVnode(v).shared;
    const guard = shared.lock.lock();
    defer shared.lock.unlock(guard);
    return .{ .bytes = shared.ring.len, .capacity = shared.ring.storage.len };
}

fn pipeStat(v: *Vnode) NodeStat {
    const len = snapshot(v).?.bytes;
    return .{
        .ino = v.ino,
        .kind = .fifo,
        .mode = v.mode,
        .size = len,
    };
}

fn pipeDestroy(v: *Vnode) void {
    const end = PipeEndNode.fromVnode(v);
    const shared = end.shared;
    const alloc = shared.allocator;

    const key = @intFromPtr(shared);
    var free_shared = false;
    {
        const guard = shared.lock.lock();
        if (end.is_write_end) {
            shared.writers_open -|= 1;
        } else {
            shared.readers_open -|= 1;
        }
        free_shared = (shared.readers_open == 0 and shared.writers_open == 0);
        shared.lock.unlock(guard);
    }

    io_wait.notifyKey(key);
    alloc.destroy(end);
    if (free_shared) {
        alloc.free(shared.ring.storage);
        alloc.destroy(shared);
    }
}
