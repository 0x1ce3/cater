//! Layer 3 connected local sockets. The rank-4 lock covers queue mutations
//! and the graph of file references in flight. A retained open description
//! pins its endpoint. Readers reserve the head across unlocked copies.
//! Wait registration, object destruction and usercopy run outside the lock.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const FileObject = @import("../vfs/file_object.zig").FileObject;
const Socket = @import("socket.zig").Socket;
const io_wait = @import("../../ke/sync/io_wait.zig");
const time = @import("../../ke/time.zig");
const IrqSpinLock = @import("../../ke/sync/spinlock.zig").IrqSpinLock;

/// One page per record or stream segment.
pub const max_payload = 4096;
/// Upper bound on the open descriptions in a control message.
pub const max_rights = 64;
/// A bounded queue in each direction supplies write backpressure.
pub const queue_depth = 8;

var lock = IrqSpinLock.init(.ipc_channel);
var discarded: std.DoublyLinkedList = .{};
var draining = false;

/// Data borrowed from a reserved queue head for one receive callback.
pub const Delivery = struct {
    bytes: []const u8,
    files: []const *FileObject,
    sender: abi.Ucred,
};

const Message = struct {
    node: std.DoublyLinkedList.Node = .{},
    allocator: std.mem.Allocator,
    storage: []u8,
    start: usize = 0,
    end: usize,
    sender: abi.Ucred,
    files: [max_rights]*FileObject = undefined,
    count: usize = 0,

    fn create(allocator: std.mem.Allocator, stream: bool, bytes: []const u8, sender: abi.Ucred) !*Message {
        const m = try allocator.create(Message);
        errdefer allocator.destroy(m);
        const storage = try allocator.alloc(u8, if (stream) max_payload else bytes.len);
        @memcpy(storage[0..bytes.len], bytes);
        m.* = .{ .allocator = allocator, .storage = storage, .end = bytes.len, .sender = sender };
        return m;
    }

    fn fromNode(node: *std.DoublyLinkedList.Node) *Message {
        return @fieldParentPtr("node", node);
    }

    fn destroy(self: *Message) void {
        const allocator = self.allocator;
        for (self.files[0..self.count]) |file| file.release();
        allocator.free(self.storage);
        allocator.destroy(self);
    }
};

// Releasing a queued socket may discard another queue. Drain iteratively to
// keep arbitrary chains of final closes off the small kernel stack.
fn drain() void {
    var guard = lock.lock();
    if (draining or discarded.first == null) {
        lock.unlock(guard);
        return;
    }
    draining = true;
    while (discarded.popFirst()) |node| {
        lock.unlock(guard);
        Message.fromNode(node).destroy();
        guard = lock.lock();
    }
    draining = false;
    lock.unlock(guard);
}

const Queue = struct {
    messages: std.DoublyLinkedList = .{},
    count: usize = 0,
    reading: bool = false,
    read_closed: bool = false,
    write_closed: bool = false,
    closed: bool = false,

    fn discardHead(self: *Queue) void {
        const node = self.messages.popFirst().?;
        self.count -= 1;
        discarded.append(node);
    }

    fn tailSpace(self: *const Queue, sender: abi.Ucred) usize {
        const node = self.messages.last orelse return 0;
        if (self.reading and node == self.messages.first) return 0;
        const last = Message.fromNode(node);
        if (last.count != 0 or last.sender.pid != sender.pid) return 0;
        return last.storage.len - last.end;
    }

    fn append(self: *Queue, message: *Message, files: []const *FileObject) !void {
        try checkAcyclic(self, files);
        for (files) |file| file.retain();
        @memcpy(message.files[0..files.len], files);
        message.count = files.len;
        self.messages.append(&message.node);
        self.count += 1;
    }
};

// A reference edge belongs to the receiving endpoint, not its peer. Inspect
// only local socket files. Exhausting the bounded traversal fails closed.
fn checkAcyclic(destination: *Queue, files: []const *FileObject) !void {
    if (files.len == 0) return;
    var seen: [64]*Queue = undefined;
    var used: usize = 0;
    try visit(destination, files, &seen, &used);
    var index: usize = 0;
    while (index < used) : (index += 1) {
        var cursor = seen[index].messages.first;
        while (cursor) |node| : (cursor = node.next) {
            const message = Message.fromNode(node);
            try visit(destination, message.files[0..message.count], &seen, &used);
        }
    }
}

fn visit(destination: *Queue, files: []const *FileObject, seen: []*Queue, used: *usize) !void {
    for (files) |file| {
        const socket = Socket.fromFile(file) orelse continue;
        const endpoint = socket.localEndpoint() orelse continue;
        const queue = endpoint.inbox();
        if (destination == queue) return error.DescriptorCycle;
        if (std.mem.indexOfScalar(*Queue, seen[0..used.*], queue) != null) continue;
        if (used.* == seen.len) return error.NoBufferSpace;
        seen[used.*] = queue;
        used.* += 1;
    }
}

const Pair = struct {
    allocator: std.mem.Allocator,
    queues: [2]Queue = .{ .{}, .{} },
};

fn deadline(timeout_us: u64, no_wait: bool) u64 {
    if (no_wait) return 0;
    if (timeout_us == 0) return std.math.maxInt(u64);
    return time.uptimeUs() +| timeout_us;
}

/// One end of a local pair. Its transport and peer identity never change.
pub const Endpoint = struct {
    pair: *Pair,
    side: u1,
    kind: u32,
    peer: abi.Ucred,

    /// Return one owning endpoint for each side of a fresh connection.
    pub fn create(allocator: std.mem.Allocator, kind: u32, left: abi.Ucred, right: abi.Ucred) ![2]Endpoint {
        const pair = try allocator.create(Pair);
        pair.* = .{ .allocator = allocator };
        return .{
            .{ .pair = pair, .side = 0, .kind = kind, .peer = right },
            .{ .pair = pair, .side = 1, .kind = kind, .peer = left },
        };
    }

    fn inbox(self: *const Endpoint) *Queue {
        return &self.pair.queues[self.side];
    }

    fn outbox(self: *const Endpoint) *Queue {
        return &self.pair.queues[self.side ^ 1];
    }

    /// Snapshot both directions under the same lock after subscribing.
    pub fn poll(self: *const Endpoint, waiter: ?*io_wait.Waiter) u16 {
        if (waiter) |w| w.watch(self.pair);
        const guard = lock.lock();
        defer lock.unlock(guard);
        const rx = self.inbox();
        const tx = self.outbox();
        const eof = rx.read_closed or tx.write_closed;
        const broken = rx.write_closed or tx.read_closed;
        var flags: u16 = 0;
        if (!rx.reading and (rx.count != 0 or eof)) flags |= abi.POLLIN;
        if (eof) flags |= abi.POLLRDHUP;
        if (tx.count < queue_depth or broken) flags |= abi.POLLOUT;
        if (eof and broken) flags |= abi.POLLHUP;
        return flags;
    }

    /// Queue a complete record or a stream prefix and retain its file references.
    pub fn send(self: *const Endpoint, bytes: []const u8, files: []const *FileObject, sender: abi.Ucred, no_wait: bool, timeout_us: u64) !usize {
        const stream = self.kind == abi.SOCK_STREAM;
        if (!stream and bytes.len > max_payload) return error.MessageTooLarge;
        if (files.len > max_rights) return error.InvalidArgument;
        if (stream and bytes.len == 0) return if (files.len == 0) 0 else error.InvalidArgument;
        const n = @min(max_payload, bytes.len);
        const limit = deadline(timeout_us, no_wait);
        const message = try Message.create(self.pair.allocator, stream, bytes[0..n], sender);
        var transferred = false;
        defer if (!transferred) message.destroy();
        const rx = self.inbox();
        const tx = self.outbox();
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) waiter.watch(self.pair);
            defer waiter.cancel();
            const guard = lock.lock();
            if (rx.write_closed or tx.read_closed) {
                lock.unlock(guard);
                return error.PeerClosed;
            }
            if (stream and files.len == 0 and tx.tailSpace(sender) >= n) {
                const tail = Message.fromNode(tx.messages.last.?);
                @memcpy(tail.storage[tail.end..][0..n], bytes[0..n]);
                tail.end += n;
                lock.unlock(guard);
                io_wait.notify(self.pair);
                return n;
            }
            if (tx.count < queue_depth) {
                const result = tx.append(message, files);
                lock.unlock(guard);
                try result;
                transferred = true;
                io_wait.notify(self.pair);
                return n;
            }
            lock.unlock(guard);
            if (time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        }
    }

    /// Null means EOF. A zero-size record still invokes the callback once.
    pub fn receive(self: *const Endpoint, capacity: usize, peek: bool, no_wait: bool, timeout_us: u64, context: anytype, comptime deliver: anytype) !?usize {
        const stream = self.kind == abi.SOCK_STREAM;
        if (stream and capacity == 0) return null;
        const limit = deadline(timeout_us, no_wait);
        const rx = self.inbox();
        const tx = self.outbox();
        const message = while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) waiter.watch(self.pair);
            defer waiter.cancel();
            const guard = lock.lock();
            if (!rx.reading) {
                if (rx.messages.first) |node| {
                    rx.reading = true;
                    lock.unlock(guard);
                    break Message.fromNode(node);
                }
                if (tx.write_closed or rx.read_closed) {
                    lock.unlock(guard);
                    return null;
                }
            }
            lock.unlock(guard);
            if (time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        };
        var consume = false;
        const available = message.end - message.start;
        const size = if (stream) @min(available, capacity) else available;
        defer self.finishRead(message, size, consume);
        try deliver(context, Delivery{
            .bytes = message.storage[message.start..][0..size],
            .files = message.files[0..message.count],
            .sender = message.sender,
        });
        consume = !peek;
        return size;
    }

    noinline fn finishRead(self: *const Endpoint, message: *Message, size: usize, consume: bool) void {
        var released: [max_rights]*FileObject = undefined;
        var count: usize = 0;
        const guard = lock.lock();
        const rx = self.inbox();
        if (consume) {
            message.start += size;
            if (message.start == message.end) {
                rx.discardHead();
            } else {
                // Rights accompany the first consumed stream byte only.
                count = message.count;
                @memcpy(released[0..count], message.files[0..count]);
                message.count = 0;
            }
        }
        rx.reading = false;
        lock.unlock(guard);
        io_wait.notify(self.pair);
        for (released[0..count]) |file| file.release();
        drain();
    }

    /// Close one or both directions. Buffered messages can still be drained.
    pub fn shutdown(self: *const Endpoint, how: u64) void {
        const guard = lock.lock();
        const rx = self.inbox();
        if (how != abi.SHUT_WR) rx.read_closed = true;
        if (how != abi.SHUT_RD) rx.write_closed = true;
        lock.unlock(guard);
        io_wait.notify(self.pair);
    }

    /// Final close detaches this endpoint's unread messages before dropping files.
    pub fn release(self: *const Endpoint) void {
        const pair = self.pair;
        const key = @intFromPtr(pair);
        const guard = lock.lock();
        const rx = self.inbox();
        std.debug.assert(!rx.reading and !rx.closed);
        rx.closed = true;
        rx.write_closed = true;
        rx.read_closed = true;
        while (rx.count != 0) rx.discardHead();
        const last = self.outbox().closed;
        lock.unlock(guard);
        io_wait.notifyKey(key);
        if (last) pair.allocator.destroy(pair);
        drain();
    }
};
