//! Layer 3 local sockets. A rank-4 lock protects identities, queues and
//! ownership edges. A retained file pins its own endpoint. Resolve peers
//! by ID and release the lock before VFS calls, waits, usercopy and close.

const vfs = @import("../../fs/vfs/mod.zig");
const names = @import("local_index.zig");
const Address = abi.LocalAddress;
const std = @import("std");
const abi = @import("cater_abi").posix;
const native = @import("cater_abi").native;
const FileObject = @import("../../fs/vfs/file_object.zig").FileObject;
/// Local transport access to retained socket descriptions. The adapter
/// borrows status words from the enclosing socket and never owns a file.
pub const Owner = struct {
    ino: u64,
    allocator: std.mem.Allocator,
    pass_credentials: *std.atomic.Value(bool),
    send_timeout: *std.atomic.Value(u64),
    receive_timeout: *std.atomic.Value(u64),
    nonblocking: *std.atomic.Value(bool),
    create: *const fn (std.mem.Allocator, u32, bool) error{OutOfMemory}!*FileObject,
    lookup: Lookup,
};
const Lookup = *const fn (*FileObject) ?*Endpoint;

const io_wait = @import("../../core/sched/io_wait.zig");
const time = @import("../../core/time.zig");
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;

/// One page per record or stream segment.
pub const max_payload = 4096;
/// Upper bound on the open descriptions in a control message.
pub const max_rights = 64;
/// A bounded queue in each direction supplies write backpressure.
pub const queue_depth = 8;

var lock = IrqSpinLock.init(.ipc_channel);
var registry = names.Registry{};
var abandoned: std.DoublyLinkedList = .{};
var discarded: std.DoublyLinkedList = .{};
var draining = false;
// All processes currently have the same real user. Count queued references
// under the transport lock, including a receive reserved across usercopy.
var in_flight: usize = 0;

/// Borrowed descriptors and the sending process's allocation ceiling.
pub const Offer = struct {
    files: []const *FileObject = &.{},
    ceiling: u64 = 0,
};

/// Data borrowed from a reserved queue head for one receive callback.
pub const Delivery = struct {
    bytes: []const u8,
    files: []const *FileObject,
    sender: abi.Ucred,
    source: *const Address,
};

const Message = struct {
    node: std.DoublyLinkedList.Node = .{},
    allocator: std.mem.Allocator,
    storage: []u8,
    start: usize = 0,
    end: usize,
    sender: abi.Ucred,
    source: Address = .{},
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

// Both detached message rights and pending accepts may cause more final
// closes. Retire them iteratively, with no transport lock during release.
fn drain() void {
    var guard = lock.lock();
    if (draining) {
        lock.unlock(guard);
        return;
    }
    draining = true;
    while (true) {
        if (discarded.popFirst()) |node| {
            lock.unlock(guard);
            Message.fromNode(node).destroy();
        } else if (abandoned.popFirst()) |node| {
            const endpoint: *Endpoint = @fieldParentPtr("pending_node", node);
            const file = endpoint.pending_file.?;
            endpoint.pending_file = null;
            lock.unlock(guard);
            file.release();
        } else break;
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

    fn discardHead(self: *Queue) void {
        const node = self.messages.popFirst().?;
        self.count -= 1;
        in_flight -= Message.fromNode(node).count;
        discarded.append(node);
    }

    fn tailSpace(self: *const Queue, sender: abi.Ucred) usize {
        const node = self.messages.last orelse return 0;
        if (self.reading and node == self.messages.first) return 0;
        const last = Message.fromNode(node);
        if (last.count != 0 or last.sender.pid != sender.pid) return 0;
        return last.storage.len - last.end;
    }

    fn append(self: *Queue, message: *Message, files: []const *FileObject, lookup: Lookup) !void {
        try checkAcyclic(self, files, lookup);
        for (files) |file| file.retain();
        @memcpy(message.files[0..files.len], files);
        message.count = files.len;
        in_flight += files.len;
        self.messages.append(&message.node);
        self.count += 1;
    }
};

// A pending connection is an ownership edge from its listener. Including
// it in the walk prevents sending the listener into its own accept queue.
const Walk = struct {
    destination: *Queue,
    lookup: Lookup,
    seen: [64]*Endpoint = undefined,
    used: usize = 0,

    fn add(self: *Walk, ep: *Endpoint) !void {
        if (self.destination == &ep.rx) return error.DescriptorCycle;
        if (std.mem.indexOfScalar(*Endpoint, self.seen[0..self.used], ep) != null) return;
        if (self.used == self.seen.len) return error.NoBufferSpace;
        self.seen[self.used] = ep;
        self.used += 1;
    }

    fn visit(self: *Walk, files: []const *FileObject) !void {
        for (files) |file| {
            try self.add(self.lookup(file) orelse continue);
        }
    }
};

fn checkAcyclic(destination: *Queue, files: []const *FileObject, lookup: Lookup) !void {
    if (files.len == 0) return;
    var walk = Walk{ .destination = destination, .lookup = lookup };
    try walk.visit(files);
    var index: usize = 0;
    while (index < walk.used) : (index += 1) {
        const ep = walk.seen[index];
        var cursor = ep.rx.messages.first;
        while (cursor) |node| : (cursor = node.next) {
            const message = Message.fromNode(node);
            try walk.visit(message.files[0..message.count]);
        }
        cursor = ep.pending.first;
        while (cursor) |node| : (cursor = node.next) {
            try walk.add(@fieldParentPtr("pending_node", node));
        }
    }
}

fn deadline(timeout_us: u64, no_wait: bool) u64 {
    if (no_wait) return 0;
    if (timeout_us == 0) return std.math.maxInt(u64);
    return time.uptimeUs() +| timeout_us;
}

// A peer may close while the caller sleeps. The key is used only for
// notification. Revalidation always uses the unique ID under the lock.
const Link = struct {
    id: u64,
    key: usize,

    fn capture(ep: *Endpoint) Link {
        return .{ .id = ep.owner.ino, .key = @intFromPtr(ep) };
    }

    fn get(self: Link) ?*Endpoint {
        return @fieldParentPtr("identity", registry.byId(self.id) orelse return null);
    }
};

fn resolve(addr: *const Address, base: ?*vfs.Vnode, kind: u32) !Link {
    if (addr.len == 2) return error.InvalidArgument;
    const inode = if (addr.pathName()) |path| blk: {
        const stat = try vfs.statPath(base, path);
        if (stat.kind != .socket) return error.ConnectionRefused;
        break :blk stat.ino;
    } else 0;
    const guard = lock.lock();
    defer lock.unlock(guard);
    const entry = registry.lookup(addr, kind, inode) orelse return error.ConnectionRefused;
    const ep: *Endpoint = @fieldParentPtr("identity", entry);
    if (ep.kind != kind) return error.ProtocolType;
    return Link.capture(ep);
}

/// Copy a bounded page of rows after an exclusive socket ID. Each page
/// is consistent even when sockets are concurrently accepted or released.
pub fn snapshot(after: u64, records: []native.LocalSocketInfo) usize {
    const guard = lock.lock();
    defer lock.unlock(guard);
    var cursor = registry.afterId(after);
    var count: usize = 0;
    while (cursor) |entry| {
        if (count == records.len) break;
        const ep: *Endpoint = @fieldParentPtr("identity", entry);
        const peer = if (ep.peer) |link| link.get() else null;
        const state: native.LocalState = if (ep.backlog != 0)
            .listen
        else if (ep.pending_file != null)
            .pending
        else if (ep.peer != null)
            if (peer != null) .connected else .disconnected
        else if (entry.bound)
            .bound
        else
            .idle;
        var row = native.LocalSocketInfo{
            .id = ep.owner.ino,
            .peer_id = if (ep.peer) |link| link.id else 0,
            .peer_pid = ep.credentials.pid,
            .kind = @intCast(ep.kind),
            .state = state,
            .queued = @intCast(if (ep.backlog != 0) ep.pending_count else ep.rx.count),
            .capacity = @intCast(if (ep.backlog != 0) ep.backlog else queue_depth),
            .shutdown = @as(u8, @intFromBool(ep.rx.read_closed)) | (@as(u8, @intFromBool(ep.rx.write_closed)) << 1),
        };
        const name = entry.address.pathName() orelse entry.address.bytes()[2..];
        row.name_len = @intCast(name.len);
        @memcpy(row.name[0..name.len], name);
        var node = ep.rx.messages.first;
        while (node) |n| : (node = n.next) {
            const msg = Message.fromNode(n);
            row.bytes += @intCast(msg.end - msg.start);
            row.files += @intCast(msg.count);
        }
        records[count] = row;
        count += 1;
        cursor = entry.next();
    }
    return count;
}

/// One endpoint per local file description. The socket owns the address
/// storage, receive queue and any unaccepted child files. Peers are weak.
pub const Endpoint = struct {
    owner: Owner,
    kind: u32,
    identity: names.Entry = .{},
    rx: Queue = .{},
    binding: bool = false,
    peer: ?Link = null,
    peer_address: Address = .{},
    credentials: abi.Ucred = .{ .pid = 0, .uid = 0xffffffff, .gid = 0xffffffff },
    duplex: bool = false,
    backlog: usize = 0,
    listening_as: abi.Ucred = .{ .pid = 0 },
    pending: std.DoublyLinkedList = .{},
    pending_count: usize = 0,
    accepting: bool = false,
    pending_node: std.DoublyLinkedList.Node = .{},
    pending_file: ?*FileObject = null,

    /// Register an endpoint in its final storage before publishing the file.
    pub fn register(self: *Endpoint) void {
        const guard = lock.lock();
        defer lock.unlock(guard);
        registry.insert(&self.identity, self.owner.ino);
    }

    fn attach(self: *Endpoint, other: *Endpoint, credentials: abi.Ucred) void {
        self.peer = Link.capture(other);
        self.peer_address = other.identity.address;
        self.credentials = credentials;
        self.duplex = true;
    }

    /// Connect two private, newly allocated endpoints.
    pub fn pair(left: *Endpoint, right: *Endpoint, owner: abi.Ucred) void {
        const guard = lock.lock();
        defer lock.unlock(guard);
        left.attach(right, owner);
        right.attach(left, owner);
    }

    /// Return a stable snapshot even if the other process has already closed.
    pub fn address(self: *Endpoint, remote: bool) !Address {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (!remote) return self.identity.address;
        if (self.peer == null) return error.NotConnected;
        return self.peer_address;
    }

    /// Snapshot the identity captured at listen, connect or pair creation.
    pub fn peerCredentials(self: *Endpoint) abi.Ucred {
        const guard = lock.lock();
        defer lock.unlock(guard);
        return self.credentials;
    }

    /// Serialize folding a pathname into an inode with concurrent bind, listen
    /// and connect. No namespace or transport lock crosses a VFS operation.
    pub fn bind(self: *Endpoint, addr: Address, base: ?*vfs.Vnode, mode: u32) !void {
        const guard = lock.lock();
        if (self.binding or self.duplex or self.identity.bound) {
            lock.unlock(guard);
            return error.InvalidArgument;
        }
        const path = addr.pathName() orelse {
            defer lock.unlock(guard);
            return registry.bind(&self.identity, addr, self.kind, 0);
        };
        if (path[path.len - 1] == '/') {
            lock.unlock(guard);
            return error.NotFound;
        }
        self.binding = true;
        lock.unlock(guard);
        const created = vfs.createSocket(base, path, mode);
        const publish = lock.lock();
        defer lock.unlock(publish);
        self.binding = false;
        const ino = created catch |err| return switch (err) {
            error.AlreadyExists, error.Busy => error.AddressInUse,
            error.NotSupported => error.SocketOperationUnsupported,
            else => err,
        };
        try registry.bind(&self.identity, addr, self.kind, ino);
    }

    /// Unlink a bound path only if its directory entry still has this inode.
    /// The VFS performs the comparison under its own directory lock.
    pub fn unlink(self: *Endpoint, base: ?*vfs.Vnode) !void {
        const guard = lock.lock();
        const addr = self.identity.address;
        const inode = self.identity.inode();
        lock.unlock(guard);
        const id = inode orelse return error.InvalidArgument;
        try vfs.unlinkSocket(base, addr.pathName().?, id);
    }

    fn autoBind(self: *Endpoint) !void {
        if (self.binding) return error.InvalidArgument;
        if (!self.duplex and !self.identity.bound and self.owner.pass_credentials.load(.monotonic))
            try registry.bind(&self.identity, .{}, self.kind, 0);
    }

    /// Listen only on a published connection-oriented address.
    pub fn listen(self: *Endpoint, backlog: usize, owner: abi.Ucred) !void {
        if (self.kind == abi.SOCK_DGRAM) return error.SocketOperationUnsupported;
        {
            const guard = lock.lock();
            defer lock.unlock(guard);
            if (!self.identity.bound or self.duplex or self.rx.read_closed) return error.InvalidArgument;
            self.backlog = std.math.clamp(backlog, 1, 64);
            self.listening_as = owner;
        }
        io_wait.notify(self);
    }

    /// Query SO_ACCEPTCONN without racing listen.
    pub fn isListening(self: *Endpoint) bool {
        const guard = lock.lock();
        defer lock.unlock(guard);
        return self.backlog != 0;
    }

    /// Connect to a stable endpoint. A datagram peer can be changed or
    /// disconnected. A stream or sequenced-packet connection queues a child.
    pub fn connect(self: *Endpoint, addr: ?Address, base: ?*vfs.Vnode, owner: abi.Ucred) !void {
        {
            const guard = lock.lock();
            defer lock.unlock(guard);
            if (self.duplex) return error.AlreadyConnected;
            if (self.backlog != 0) return error.InvalidArgument;
            try self.autoBind();
        }
        if (self.kind == abi.SOCK_DGRAM) {
            const target = if (addr) |*a| try resolve(a, base, self.kind) else null;
            {
                const guard = lock.lock();
                defer lock.unlock(guard);
                if (target) |link| {
                    const other = link.get() orelse return error.ConnectionRefused;
                    if (!other.accepts(self)) return error.PeerFiltered;
                    self.peer_address = other.identity.address;
                } else self.peer_address = .{};
                self.peer = target;
            }
            io_wait.notify(self);
            return;
        }
        const target = try resolve(&(addr orelse return error.InvalidArgument), base, self.kind);
        const child = try self.owner.create(self.owner.allocator, self.kind, false);
        errdefer child.release();
        const no_wait = self.owner.nonblocking.load(.monotonic);
        const limit = deadline(self.owner.send_timeout.load(.monotonic), no_wait);
        while (true) {
            var keys: [3]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) {
                waiter.watch(self);
                waiter.watchKey(target.key);
            }
            defer waiter.cancel();
            if (try self.enqueue(target, child, owner)) {
                io_wait.notifyKey(target.key);
                io_wait.notify(self);
                return;
            }
            if (time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        }
    }

    fn enqueue(self: *Endpoint, target: Link, file: *FileObject, owner: abi.Ucred) !bool {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.duplex) return error.AlreadyConnected;
        if (self.backlog != 0 or self.binding) return error.InvalidArgument;
        const server = target.get() orelse return error.ConnectionRefused;
        if (server.backlog == 0 or server.rx.read_closed) return error.ConnectionRefused;
        if (server.pending_count >= server.backlog) return false;
        const endpoint = self.owner.lookup(file).?;
        const child = endpoint.owner;
        child.pass_credentials.store(server.owner.pass_credentials.load(.monotonic), .monotonic);
        child.receive_timeout.store(server.owner.receive_timeout.load(.monotonic), .monotonic);
        child.send_timeout.store(server.owner.send_timeout.load(.monotonic), .monotonic);
        endpoint.identity.address = server.identity.address;
        self.attach(endpoint, server.listening_as);
        endpoint.attach(self, owner);
        endpoint.pending_file = file;
        server.pending.append(&endpoint.pending_node);
        server.pending_count += 1;
        return true;
    }

    /// Reserve a pending connection during the address copy. On success
    /// transfer the queue's file reference to the caller. On error retry it.
    pub fn accept(self: *Endpoint, context: anytype, comptime deliver: anytype) !*FileObject {
        if (self.kind == abi.SOCK_DGRAM) return error.SocketOperationUnsupported;
        const no_wait = self.owner.nonblocking.load(.monotonic);
        const limit = deadline(self.owner.receive_timeout.load(.monotonic), no_wait);
        const child: *Endpoint = while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) waiter.watch(self);
            defer waiter.cancel();
            const guard = lock.lock();
            if (self.backlog == 0 or self.rx.read_closed) {
                lock.unlock(guard);
                return error.InvalidArgument;
            }
            if (!self.accepting and self.pending.first != null) {
                self.accepting = true;
                const node = self.pending.first.?;
                lock.unlock(guard);
                break @fieldParentPtr("pending_node", node);
            }
            lock.unlock(guard);
            if (time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        };
        var commit = false;
        defer {
            const guard = lock.lock();
            if (commit) {
                self.pending.remove(&child.pending_node);
                child.pending_file = null;
                self.pending_count -= 1;
            }
            self.accepting = false;
            if (self.rx.read_closed) self.discardPending();
            lock.unlock(guard);
            io_wait.notify(self);
            drain();
        }
        try deliver(context, child.peer_address.bytes());
        commit = true;
        return child.pending_file.?;
    }

    fn accepts(self: *Endpoint, sender: *Endpoint) bool {
        if (self.kind != abi.SOCK_DGRAM) return true;
        const link = self.peer orelse return true;
        return link.id == sender.owner.ino;
    }

    fn atEnd(self: *Endpoint) bool {
        if (self.rx.read_closed) return true;
        if (!self.duplex) return false;
        const other = self.peer.?.get() orelse return true;
        return other.rx.write_closed;
    }

    /// Watch the local role and the generation checked peer before sampling
    /// readable bytes, pending accepts, write space and shutdown state.
    pub fn poll(self: *Endpoint, waiter: ?*io_wait.Waiter) u16 {
        if (waiter) |w| {
            w.watchFiltered(@intFromPtr(self), ~abi.POLLOUT);
            const sample = lock.lock();
            const peer = self.peer;
            lock.unlock(sample);
            if (peer) |link| w.watchFiltered(link.key, abi.POLLOUT);
        }
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.backlog != 0) {
            if (self.rx.read_closed) return abi.POLLHUP;
            return if (!self.accepting and self.pending_count != 0) abi.POLLIN else 0;
        }
        if (!self.duplex and self.kind != abi.SOCK_DGRAM) return abi.POLLOUT | abi.POLLHUP;
        const other = if (self.peer) |link| link.get() else null;
        const eof = self.atEnd();
        const broken = self.rx.write_closed or (if (other) |ep| ep.rx.read_closed else self.peer != null);
        var flags: u16 = 0;
        if (!self.rx.reading and (self.rx.count != 0 or eof)) flags |= abi.POLLIN;
        if (eof) flags |= abi.POLLRDHUP;
        if (broken or other == null or other.?.rx.count < queue_depth) flags |= abi.POLLOUT;
        if (eof and broken) flags |= abi.POLLHUP;
        return flags;
    }

    fn sendTarget(self: *Endpoint, addr: ?Address, base: ?*vfs.Vnode) !Link {
        {
            const guard = lock.lock();
            defer lock.unlock(guard);
            if (self.kind == abi.SOCK_DGRAM) try self.autoBind();
            if (addr == null) {
                if (self.peer) |link| return link;
                return if (self.kind == abi.SOCK_DGRAM) error.DestinationRequired else error.NotConnected;
            }
            if (self.kind != abi.SOCK_DGRAM or self.duplex) return error.AlreadyConnected;
        }
        return resolve(&addr.?, base, self.kind);
    }

    /// Queue a complete record or a stream prefix. A full target is rechecked
    /// using its ID, so a newly bound socket cannot receive a stalled send.
    pub fn send(self: *Endpoint, bytes: []const u8, offer: Offer, sender: abi.Ucred, no_wait: bool, timeout_us: u64, addr: ?Address, base: ?*vfs.Vnode) !usize {
        const stream = self.kind == abi.SOCK_STREAM;
        if (!stream and bytes.len > max_payload) return error.MessageTooLarge;
        const files = offer.files;
        if (files.len > max_rights) return error.InvalidArgument;
        const target = try self.sendTarget(addr, base);
        if (stream and bytes.len == 0) return if (files.len == 0) 0 else error.InvalidArgument;
        const n = @min(max_payload, bytes.len);
        const limit = deadline(timeout_us, no_wait);
        const message = try Message.create(self.owner.allocator, stream, bytes[0..n], sender);
        var transferred = false;
        defer if (!transferred) message.destroy();
        while (true) {
            var keys: [3]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) {
                waiter.watch(self);
                waiter.watchKey(target.key);
            }
            defer waiter.cancel();
            const guard = lock.lock();
            const other = target.get() orelse {
                defer lock.unlock(guard);
                return if (self.duplex) error.PeerClosed else error.ConnectionRefused;
            };
            if (!other.accepts(self)) {
                lock.unlock(guard);
                return error.PeerFiltered;
            }
            const tx = &other.rx;
            if (self.rx.write_closed or tx.read_closed) {
                lock.unlock(guard);
                return error.PeerClosed;
            }
            // Linux tests the outstanding count before admitting a whole
            // control message. It never splits a rights list on send.
            if (files.len != 0 and in_flight > offer.ceiling) {
                lock.unlock(guard);
                return error.TooManyReferences;
            }
            if (stream and files.len == 0 and tx.tailSpace(sender) >= n) {
                const tail = Message.fromNode(tx.messages.last.?);
                @memcpy(tail.storage[tail.end..][0..n], bytes[0..n]);
                tail.end += n;
                lock.unlock(guard);
                io_wait.notifyKeyEvents(target.key, abi.POLLIN);
                return n;
            }
            if (tx.count < queue_depth) {
                message.source = self.identity.address;
                const result = tx.append(message, files, self.owner.lookup);
                lock.unlock(guard);
                try result;
                transferred = true;
                io_wait.notifyKeyEvents(target.key, abi.POLLIN);
                return n;
            }
            lock.unlock(guard);
            if (time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        }
    }

    /// Null means EOF. A zero-size record still invokes the callback once.
    pub fn receive(self: *Endpoint, capacity: usize, peek: bool, no_wait: bool, timeout_us: u64, context: anytype, comptime deliver: anytype) !?usize {
        const stream = self.kind == abi.SOCK_STREAM;
        if (stream and capacity == 0) return null;
        const limit = deadline(timeout_us, no_wait);
        const rx = &self.rx;
        const message = while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) waiter.watch(self);
            defer waiter.cancel();
            const guard = lock.lock();
            if (!self.duplex and self.kind != abi.SOCK_DGRAM) {
                lock.unlock(guard);
                return error.NotConnected;
            }
            if (!rx.reading) {
                if (rx.messages.first) |node| {
                    rx.reading = true;
                    lock.unlock(guard);
                    break Message.fromNode(node);
                }
                if (self.atEnd()) {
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
            .source = &message.source,
        });
        consume = !peek;
        return size;
    }

    noinline fn finishRead(self: *Endpoint, message: *Message, size: usize, consume: bool) void {
        var released: [max_rights]*FileObject = undefined;
        var count: usize = 0;
        const guard = lock.lock();
        const rx = &self.rx;
        if (consume) {
            message.start += size;
            if (message.start == message.end) {
                rx.discardHead();
            } else {
                // Rights accompany the first consumed stream byte only.
                count = message.count;
                @memcpy(released[0..count], message.files[0..count]);
                in_flight -= count;
                message.count = 0;
            }
        }
        rx.reading = false;
        lock.unlock(guard);
        io_wait.notifyEvents(self, if (consume) abi.POLLOUT else 0);
        for (released[0..count]) |file| file.release();
        drain();
    }

    // A pending head belongs to the accepting thread until its unlocked
    // address copy finishes. Retire the other connections immediately.
    fn discardPending(self: *Endpoint) void {
        const keep: usize = @intFromBool(self.accepting);
        while (self.pending_count > keep) {
            abandoned.append(self.pending.popLast().?);
            self.pending_count -= 1;
        }
    }

    /// Close one or both directions. Buffered messages can still be drained.
    pub fn shutdown(self: *Endpoint, how: u64) !void {
        const guard = lock.lock();
        if (!self.duplex and self.kind != abi.SOCK_DGRAM and self.backlog == 0) {
            lock.unlock(guard);
            return error.NotConnected;
        }
        if (how != abi.SHUT_WR) {
            self.rx.read_closed = true;
            self.discardPending();
        }
        if (how != abi.SHUT_RD) self.rx.write_closed = true;
        const peer = self.peer;
        lock.unlock(guard);
        io_wait.notify(self);
        if (peer) |link| io_wait.notifyKey(link.key);
        drain();
    }

    /// Remove the weak identity before dropping pending accepts and rights.
    pub fn release(self: *Endpoint) void {
        const guard = lock.lock();
        std.debug.assert(!self.rx.reading and !self.accepting and self.pending_file == null);
        registry.remove(&self.identity);
        while (self.rx.count != 0) self.rx.discardHead();
        self.discardPending();
        const peer = self.peer;
        lock.unlock(guard);
        io_wait.notify(self);
        if (peer) |link| io_wait.notifyKey(link.key);
        drain();
    }
};
