//! Anonymous POSIX byte-stream pipe (`pipe2`).
//!
//! Exposes a connected `(read_file, write_file)` pair of `FileObject`s backed by
//! a 4 KiB circular buffer. Subscribe before taking the rank-4 ring lock and
//! notify after releasing it to avoid both missed wakes and lock inversion.

const io_wait = @import("../../ke/sync/io_wait.zig");
const std = @import("std");
const mem = std.mem;
const ring_buffer = @import("../../lib/ring_buffer.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const posix_abi = @import("../../abi/posix.zig");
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
    ring: ring_buffer.RingBuffer(u8, 4096) = .{},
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
    .stat = pipeStat,
    .destroy = pipeDestroy,
};

/// Allocates a connected anonymous pipe pair (`O_RDONLY` reader + `O_WRONLY` writer).
pub fn createPair(allocator: mem.Allocator, extra_flags: u32) error{OutOfMemory}!PipePair {
    const shared = try allocator.create(PipeShared);
    errdefer allocator.destroy(shared);
    shared.* = .{ .allocator = allocator };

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
        return if (shared.ring.isFull()) 0 else posix_abi.POLLOUT;
    }
    var ready: u16 = if (shared.ring.isEmpty()) 0 else posix_abi.POLLIN;
    if (shared.writers_open == 0) ready |= posix_abi.POLLHUP;
    return ready;
}

fn pipeRead(v: *Vnode, _: u64, buf: []u8) VfsError!usize {
    const end = PipeEndNode.fromVnode(v);
    if (end.is_write_end) return error.PermissionDenied;
    if (buf.len == 0) return 0;

    const shared = end.shared;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(shared);
        defer waiter.cancel();
        const guard = shared.lock.lock();
        if (!shared.ring.isEmpty()) {
            const full = shared.ring.isFull();
            var count: usize = 0;
            while (count < buf.len) {
                if (shared.ring.pop()) |b| {
                    buf[count] = b;
                    count += 1;
                } else {
                    break;
                }
            }
            shared.lock.unlock(guard);
            if (full) io_wait.notifyEvents(shared, posix_abi.POLLOUT);
            return count;
        }

        if (shared.writers_open == 0) {
            shared.lock.unlock(guard);
            return 0; // EOF: all write ends closed
        }

        if (end.nonblocking.load(.monotonic)) {
            shared.lock.unlock(guard);
            return error.WouldBlock;
        }
        shared.lock.unlock(guard);
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

fn pipeWrite(v: *Vnode, _: u64, data: []const u8) VfsError!usize {
    const end = PipeEndNode.fromVnode(v);
    if (!end.is_write_end) return error.PermissionDenied;
    if (data.len == 0) return 0;

    const shared = end.shared;
    var written: usize = 0;
    while (written < data.len) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(shared);
        defer waiter.cancel();
        const guard = shared.lock.lock();
        if (shared.readers_open == 0) {
            shared.lock.unlock(guard);
            return if (written > 0) written else error.BrokenPipe;
        }

        // Keep small nonblocking writes atomic. A retry must not duplicate a prefix.
        if (end.nonblocking.load(.monotonic) and data.len - written > shared.ring.items.len - shared.ring.len()) {
            shared.lock.unlock(guard);
            return if (written != 0) written else error.WouldBlock;
        }
        if (!shared.ring.isFull()) {
            const empty = shared.ring.isEmpty();
            while (written < data.len and !shared.ring.isFull()) {
                shared.ring.push(data[written]) catch break;
                written += 1;
            }
            shared.lock.unlock(guard);
            if (empty) io_wait.notifyEvents(shared, posix_abi.POLLIN);
            // Return once any bytes are pushed when matching POSIX short-write behavior if full next,
            // or continue until full payload is delivered for small pipe writes.
            continue;
        }

        shared.lock.unlock(guard);
        waiter.waitInterruptible(std.math.maxInt(u64)) catch |e| {
            return if (written != 0) written else e;
        };
    }
    return written;
}

fn pipeStat(v: *Vnode) NodeStat {
    const end = PipeEndNode.fromVnode(v);
    const guard = end.shared.lock.lock();
    const len = end.shared.ring.len();
    end.shared.lock.unlock(guard);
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
        alloc.destroy(shared);
    }
}
