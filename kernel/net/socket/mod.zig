//! Layer 3 Internet, local and route netlink sockets. A VFS reference pins the
//! transport across dup, fork and blocking I/O. The rank-3 lock guards TCP
//! publication and UDP options. The interface mutex serializes UDP binding and I/O.

const io_wait = @import("../../core/sched/io_wait.zig");
const std = @import("std");
const net = @import("../mod.zig");
const routes = @import("../route.zig");
const udp = @import("../udp/mod.zig");
const udp6 = @import("../udp/udp6.zig");
const streams = @import("../tcp/table.zig");
const ip_options = @import("../ipv4/ip_options.zig");
const local_transport = @import("local.zig");
const Routing = @import("../netlink/socket.zig").Endpoint;
const process = @import("../../process/process.zig");
const vnode = @import("../../fs/vfs/vnode.zig");
const FileObject = @import("../../fs/vfs/file_object.zig").FileObject;
const posix = @import("cater_abi").posix;
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;
const Vnode = vnode.Vnode;
const VfsError = vnode.VfsError;

/// The socket type is immutable. Transport storage is allocated lazily.
pub const Socket = struct {
    node: Vnode,
    allocator: std.mem.Allocator,
    lock: IrqSpinLock = IrqSpinLock.init(.object_handle),
    connecting: bool = false,
    stream_device: u32 = 0,
    binding: ?*net.TcpListener = null,
    stream: ?*net.TcpStream = null,
    transport: union(enum) { stream, stream6, udp: net.Datagram, udp6: net.Datagram6, routing: Routing } = .stream,
    local: ?local_transport.Endpoint = null,
    pass_credentials: std.atomic.Value(bool) = .init(false),
    send_timeout: std.atomic.Value(u64) = .init(0),
    ip_options: ip_options.Options = .{},
    receive_timeout: std.atomic.Value(u64),
    nonblocking: std.atomic.Value(bool) = .init(false),

    const ops = vnode.VnodeOps{
        .read = read,
        .nonblocking = mode,
        .poll = poll,
        .write = write,
        .stat = stat,
        .destroy = destroy,
    };

    /// Creates an anonymous read/write file. CLOEXEC belongs to the fd slot.
    pub fn create(allocator: std.mem.Allocator, is_datagram: bool, v6: bool) !*FileObject {
        const socket = try allocator.create(Socket);
        socket.* = .{
            .node = Vnode.init(.socket, 0o600, &ops),
            .allocator = allocator,
            .receive_timeout = .init(if (is_datagram) net.timeout_us else net.stream_timeout_us),
            .transport = if (is_datagram)
                (if (v6) .{ .udp6 = .{} } else .{ .udp = .{} })
            else if (v6) .stream6 else .stream,
        };
        defer socket.node.release();
        return FileObject.create(allocator, &socket.node, posix.O_RDWR);
    }

    /// Create an unbound NETLINK_ROUTE socket without an Internet port.
    pub fn createRouting(allocator: std.mem.Allocator, kind: u32, nonblock: bool) !*FileObject {
        const file = try create(allocator, false, false);
        const socket = fromFile(file).?;
        socket.transport = .{ .routing = .{ .allocator = allocator, .kind = kind } };
        socket.receive_timeout.store(0, .monotonic);
        socket.nonblocking.store(nonblock, .monotonic);
        return file;
    }

    /// Borrow routing state only for the duration of a file reference.
    pub fn routing(self: *Socket) ?*Routing {
        return if (self.transport == .routing) &self.transport.routing else null;
    }

    fn localFromFile(file: *FileObject) ?*local_transport.Endpoint {
        const socket = fromFile(file) orelse return null;
        return socket.localEndpoint();
    }

    /// Initialize the endpoint in its permanent storage before publishing it.
    pub fn createLocal(allocator: std.mem.Allocator, kind: u32, nonblock: bool) error{OutOfMemory}!*FileObject {
        const file = try create(allocator, false, false);
        const socket = fromFile(file).?;
        socket.local = .{ .kind = kind, .owner = .{
            .ino = socket.node.ino,
            .allocator = allocator,
            .pass_credentials = &socket.pass_credentials,
            .send_timeout = &socket.send_timeout,
            .receive_timeout = &socket.receive_timeout,
            .nonblocking = &socket.nonblocking,
            .create = createLocal,
            .lookup = localFromFile,
        } };
        socket.receive_timeout.store(0, .monotonic);
        socket.nonblocking.store(nonblock, .monotonic);
        socket.localEndpoint().?.register();
        return file;
    }

    /// Create both descriptions before linking their queues.
    pub fn createPair(allocator: std.mem.Allocator, kind: u32, nonblock: bool, owner: posix.Ucred) ![2]*FileObject {
        const a = try createLocal(allocator, kind, nonblock);
        errdefer a.release();
        const b = try createLocal(allocator, kind, nonblock);
        local_transport.Endpoint.pair(fromFile(a).?.localEndpoint().?, fromFile(b).?.localEndpoint().?, owner);
        return .{ a, b };
    }

    /// Borrow a stable endpoint while holding a file reference.
    pub fn localEndpoint(self: *Socket) ?*local_transport.Endpoint {
        return if (self.local) |*endpoint_value| endpoint_value else null;
    }

    /// Report the socket type independently of the underlying transport.
    pub fn socketType(self: *Socket) u32 {
        if (self.routing()) |ep| return ep.kind;
        if (self.localEndpoint()) |ep| return ep.kind;
        return if (self.isDatagram()) posix.SOCK_DGRAM else posix.SOCK_STREAM;
    }

    /// Borrows the socket for the lifetime of a retained file description.
    pub fn fromFile(file: *FileObject) ?*Socket {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// The family is fixed when the file is created, including accept.
    pub fn isIpv6(self: *const Socket) bool {
        return self.transport == .stream6 or self.transport == .udp6;
    }

    /// Check for either Internet datagram transport.
    pub fn isDatagram(self: *const Socket) bool {
        return self.transport == .udp or self.transport == .udp6;
    }

    /// Borrow IPv6 UDP state with the retained file.
    pub fn asDatagram6(self: *Socket) ?*net.Datagram6 {
        return if (self.transport == .udp6) &self.transport.udp6 else null;
    }

    /// Borrow IPv4 UDP state with the retained file.
    pub fn asDatagram(self: *Socket) ?*net.Datagram {
        return if (self.transport == .udp) &self.transport.udp else null;
    }

    /// The socket lock protects the selector until beginChange freezes it.
    /// Datagram selectors use the port table lock for the same purpose.
    pub fn device(self: *Socket, replacement: ?u32) !u32 {
        if (self.localEndpoint() != null) return error.SocketOperationUnsupported;
        if (self.asDatagram()) |d| return d.device(replacement);
        if (self.asDatagram6()) |d| return d.device(replacement);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (replacement) |index| {
            if (index != 0 and !net.present(index)) return error.NoDevice;
            if (self.stream_device != index) {
                if (self.connecting or self.binding != null or self.stream != null) return error.InvalidArgument;
                self.stream_device = index;
            }
        }
        return self.stream_device;
    }

    /// V6ONLY is fixed, and cannot be changed after a stream is bound.
    pub fn setStreamV6Only(self: *Socket, value: i32) !void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (value != 1 or self.binding != null or self.stream != null or self.connecting) return error.InvalidArgument;
    }

    /// Read the active path MTU without holding the socket spinlock.
    pub fn streamMtu6(self: *Socket) !i32 {
        const stream = try self.connected();
        const iface = stream.iface;
        iface.lock.lock();
        defer iface.lock.unlock();
        return if (iface.stack6.config.owns(stream.flow.target.v6)) 1500 else iface.stack6.config.info.mtu;
    }

    /// Capture a consistent set of defaults before entering the transport.
    pub fn ipOptions(self: *Socket) ip_options.Options {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return self.ip_options;
    }

    /// Change only one option across all aliases without racing other setters.
    pub fn setIpOption(self: *Socket, option: ip_options.Option, value: i32) !void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        try self.ip_options.set(option, value);
    }

    /// Serializes changes of role across aliases without holding a spinlock
    /// during port allocation, handshake or interface mutex acquisition.
    fn beginChange(self: *Socket) !?*net.TcpListener {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (self.stream != null) return error.AlreadyConnected;
        if (self.connecting) return error.AlreadyConnecting;
        self.connecting = true;
        return self.binding;
    }

    fn finishChange(self: *Socket, binding: ?*net.TcpListener) void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        self.binding = binding;
        self.connecting = false;
        io_wait.notify(self);
    }

    /// Binds either transport to a local address and optional port.
    pub fn bind(self: *Socket, local: udp.Address) !void {
        if (self.asDatagram()) |d| return d.bind(local);
        return self.bindStream(.{ .ip = .{ .v4 = local.ip }, .port = local.port });
    }

    /// Reject multicast and conflicting zones before taking a stream port.
    pub fn bind6(self: *Socket, local: udp6.Address) !void {
        if (self.asDatagram6()) |d| return d.bind(local);
        if (local.ip.isMulticast()) return error.InvalidArgument;
        return self.bindStream(.{ .ip = .{ .v6 = local.ip }, .port = local.port, .device = local.scope });
    }

    fn bindStream(self: *Socket, local: streams.Address) !void {
        const old = try self.beginChange();
        errdefer self.finishChange(old);
        if (old != null) return error.InvalidArgument;
        var selected = local;
        if (local.ip == .v6) {
            const address = udp6.Address{ .ip = local.ip.v6, .port = local.port, .scope = local.device };
            selected.device = (try address.normalize(self.stream_device)).scope;
        }
        selected.device = try routes.combine(selected.device, self.stream_device);
        self.finishChange(try net.tcpBind(selected, null));
    }

    /// An unbound listener automatically selects a wildcard ephemeral port.
    pub fn listen(self: *Socket, backlog: usize) !void {
        if (self.isDatagram()) return error.SocketOperationUnsupported;
        const old = try self.beginChange();
        errdefer self.finishChange(old);
        if (old) |binding| {
            try net.tcpListen(binding, backlog);
            self.finishChange(binding);
        } else {
            const ip: streams.Ip = if (self.isIpv6()) .{ .v6 = .any } else .{ .v4 = 0 };
            self.finishChange(try net.tcpBind(.{ .ip = ip, .port = 0, .device = self.stream_device }, backlog));
        }
    }

    /// A retained socket keeps its binding alive, even during concurrent close.
    fn bound(self: *Socket) ?*net.TcpListener {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return self.binding;
    }

    /// True only after a successful listen on this open description.
    pub fn isListening(self: *Socket) bool {
        if (self.localEndpoint()) |ep| return ep.isListening();
        return net.isListening(self.bound() orelse return false);
    }

    fn mode(node: *Vnode) *std.atomic.Value(bool) {
        const self: *Socket = @fieldParentPtr("node", node);
        return &self.nonblocking;
    }

    fn poll(node: *Vnode, waiter: ?*io_wait.Waiter) u16 {
        const self: *Socket = @fieldParentPtr("node", node);
        if (self.routing()) |ep| return ep.poll(waiter);
        if (self.localEndpoint()) |ep| return ep.poll(waiter);
        if (self.asDatagram()) |d| return d.poll(waiter);
        if (self.asDatagram6()) |d| return d.poll(waiter);
        if (waiter) |w| w.watch(self);
        const guard = self.lock.lock();
        const stream = self.stream;
        const binding = self.binding;
        const changing = self.connecting;
        self.lock.unlock(guard);
        if (stream) |s| return s.poll(waiter);
        if (binding) |b| return net.pollBinding(b, waiter);
        return if (changing) 0 else posix.POLLHUP;
    }

    /// Consume the pending asynchronous error shared by duplicates.
    pub fn takeError(self: *Socket) ?anyerror {
        if (self.asDatagram()) |d| return d.takeError();
        if (self.asDatagram6()) |d| return d.takeError();
        const stream = self.connected() catch return null;
        return stream.takeError();
    }

    /// Release a reserved error and preserve it on a failed user copy.
    pub fn finishError(self: *Socket, success: bool) void {
        if (self.asDatagram()) |d| return d.finishError(success);
        if (self.asDatagram6()) |d| return d.finishError(success);
        if (success) return;
        const stream = self.connected() catch return;
        stream.restoreError();
    }

    /// A new file gets the connected stream and inherits the receive timeout.
    pub fn accept(self: *Socket) !*FileObject {
        if (self.isDatagram()) return error.SocketOperationUnsupported;
        const listener = self.bound() orelse return error.InvalidArgument;
        const file = try create(self.allocator, false, self.isIpv6());
        errdefer file.release();
        const child = fromFile(file).?;
        const timeout = self.receive_timeout.load(.monotonic);
        child.stream = try net.tcpAccept(listener, timeout, self.nonblocking.load(.monotonic));
        child.stream_device = self.stream_device;
        child.receive_timeout.store(timeout, .monotonic);
        return file;
    }

    /// Reserves a single active open across aliases, without holding a
    /// descriptor or vnode lock across ARP, TCP or scheduler waits.
    pub fn connect(self: *Socket, address: u32, port: u16) !void {
        if (self.asDatagram()) |d| return d.connect(.{ .ip = address, .port = port });
        return self.connectStream(.{ .v4 = address }, port, 0);
    }

    /// A bound device supplies an omitted zone for link-local peers.
    pub fn connect6(self: *Socket, address: ?udp6.Address) !void {
        if (self.asDatagram6()) |d| return d.connect(address);
        const peer = address orelse return error.AddressFamilyUnsupported;
        return self.connectStream(.{ .v6 = peer.ip }, peer.port, peer.scope);
    }

    fn connectStream(self: *Socket, address: streams.Ip, port: u16, scope: u32) !void {
        const old = self.beginChange() catch |err| {
            if (err == error.AlreadyConnected) {
                const stream = try self.connected();
                if (!stream.established()) return error.AlreadyConnecting;
            }
            return err;
        };
        const async_open = self.nonblocking.load(.monotonic);
        const result = self.openOn(address, port, scope, old, async_open);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        self.connecting = false;
        io_wait.notify(self);
        self.stream = try result;
        if (async_open) return error.InProgress;
    }

    fn openOn(self: *Socket, address: streams.Ip, port: u16, scope: u32, old: ?*net.TcpListener, async_open: bool) !*net.TcpStream {
        var index = self.stream_device;
        if (old) |binding| index = try routes.combine(index, binding.local.device);
        if (address == .v6) {
            const peer = udp6.Address{ .ip = address.v6, .port = port, .scope = scope };
            index = try routes.combine(index, (try peer.normalize(index)).scope);
        }
        return net.tcpConnectOn(address, port, old, async_open, index);
    }

    fn connected(self: *Socket) error{NotConnected}!*net.TcpStream {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return self.stream orelse error.NotConnected;
    }

    /// A retained file pins the immutable addresses after a successful open.
    pub fn endpoint(self: *Socket, peer: bool) !udp.Address {
        if (self.asDatagram()) |d| {
            return if (peer) d.peerAddress() else d.localAddress();
        }
        const address = try self.streamAddress(peer);
        return .{ .ip = address.ip.v4, .port = address.port };
    }

    /// Reconstruct the link zone when returning a stream name to Linux.
    pub fn endpoint6(self: *Socket, peer: bool) !udp6.Address {
        if (self.asDatagram6()) |d| return if (peer) d.peerAddress() else d.localAddress();
        const address = try self.streamAddress(peer);
        const ip = address.ip.v6;
        return .{ .ip = ip, .port = address.port, .scope = if (ip.isLinkLocal()) address.device else 0 };
    }

    fn streamAddress(self: *Socket, peer: bool) !streams.Address {
        const stream = self.connected() catch {
            if (peer) return error.NotConnected;
            if (self.bound()) |binding| return binding.local;
            return .{ .ip = if (self.isIpv6()) .{ .v6 = .any } else .{ .v4 = 0 }, .port = 0 };
        };
        const flow = &stream.flow;
        if (peer and !stream.established()) return error.NotConnected;
        if (peer) return .{ .ip = flow.target, .port = flow.client.port, .device = flow.link };
        return .{ .ip = flow.source, .port = flow.client.local, .device = flow.link };
    }

    /// A user copy must complete before TCP consumes its reserved prefix.
    pub fn readInto(self: *Socket, size: usize, context: anytype, comptime deliver: anytype) !usize {
        const stream = try self.connected();
        return stream.read(size, self.receive_timeout.load(.monotonic), self.nonblocking.load(.monotonic), context, deliver);
    }

    /// Receive a byte prefix using the effective per-call deadline and flags.
    pub fn receiveStream(self: *Socket, size: usize, timeout: u64, dont_wait: bool, peek: bool, context: anytype, comptime deliver: anytype) !usize {
        const stream = try self.connected();
        return stream.readMode(size, timeout, dont_wait, peek, context, deliver);
    }

    /// Per-call nonblocking sends preserve the shared file description flags.
    pub fn sendStream(self: *Socket, bytes: []const u8, dont_wait: bool) !usize {
        const stream = self.connected() catch return error.PeerClosed;
        return stream.writeMode(bytes, dont_wait);
    }

    /// Disable one or both transfer directions for all aliases of this socket.
    pub fn shutdown(self: *Socket, how: u64) !void {
        if (how > posix.SHUT_RDWR) return error.InvalidArgument;
        if (self.localEndpoint()) |ep| return ep.shutdown(how);
        if (self.asDatagram()) |d| return d.shutdown(how);
        if (self.asDatagram6()) |d| return d.shutdown(how);
        const stream = try self.connected();
        if (how != posix.SHUT_WR) try stream.shutdownRead();
        if (how != posix.SHUT_RD) _ = try stream.writeMode(null, self.nonblocking.load(.monotonic));
    }

    fn copy(buf: []u8, data: []const u8) error{}!void {
        const n = @min(buf.len, data.len);
        @memcpy(buf[0..n], data[0..n]);
    }

    fn copyPacket(buf: []u8, packet: anytype) error{}!void {
        return copy(buf, packet.data[0..@min(buf.len, packet.len)]);
    }

    fn copyLocal(buf: []u8, delivery: local_transport.Delivery) error{}!void {
        return copy(buf, delivery.bytes[0..@min(buf.len, delivery.bytes.len)]);
    }

    fn read(node: *Vnode, _: u64, buf: []u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
        if (self.routing()) |ep| {
            const n = ep.receive(false, self.nonblocking.load(.monotonic), self.receive_timeout.load(.monotonic), buf, copy) catch |err| return ioError(err);
            return @min(n, buf.len);
        }
        if (self.localEndpoint()) |ep| {
            const n = ep.receive(buf.len, false, self.nonblocking.load(.monotonic), self.receive_timeout.load(.monotonic), buf, copyLocal) catch |err| return ioError(err);
            return @min(n orelse 0, buf.len);
        }
        if (self.asDatagram6()) |d| {
            const n = d.receive(false, self.nonblocking.load(.monotonic), self.receive_timeout.load(.monotonic), buf, copyPacket) catch |err| return ioError(err);
            return @min(n, buf.len);
        }
        if (self.asDatagram()) |d| {
            const n = d.receive(false, self.nonblocking.load(.monotonic), self.receive_timeout.load(.monotonic), buf, copyPacket) catch |err| return ioError(err);
            return @min(n, buf.len);
        }
        return self.readInto(buf.len, buf, copy) catch |err| return ioError(err);
    }

    fn write(node: *Vnode, _: u64, data: []const u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
        return self.sendBytes(data, false);
    }

    /// Use the existing send path for a pipe prefix without changing the
    /// nonblocking state of this socket or any of its aliases.
    pub fn sendBytes(self: *Socket, data: []const u8, force_nonblocking: bool) VfsError!usize {
        const no_wait = force_nonblocking or self.nonblocking.load(.monotonic);
        if (self.routing()) |ep| {
            const pid = if (process.current()) |p| p.pid else 0;
            return ep.send(pid, .{}, data) catch |err| ioError(err);
        }
        if (self.localEndpoint()) |ep| {
            const pid = if (process.current()) |p| p.pid else 0;
            return ep.send(data, .{}, .{ .pid = @intCast(pid) }, no_wait, self.send_timeout.load(.monotonic), null, null) catch |err| ioError(err);
        }
        if (self.asDatagram6()) |d| {
            const tx = self.ipOptions().transmit6("") catch unreachable;
            d.send(null, data, tx, no_wait) catch |err| return ioError(err);
            return data.len;
        }
        if (self.asDatagram()) |d| {
            d.send(null, data, self.ipOptions().tx, no_wait) catch |err| return ioError(err);
            return data.len;
        }
        return self.sendStream(data, no_wait) catch |err| return ioError(err);
    }

    fn ioError(err: anyerror) VfsError {
        return switch (err) {
            error.Interrupted => error.Interrupted,
            error.PermissionDenied => error.PermissionDenied,
            error.OutOfMemory => error.OutOfMemory,
            error.NotConnected => error.NotConnected,
            error.DestinationRequired => error.DestinationRequired,
            error.ConnectionReset => error.ConnectionReset,
            error.PeerClosed => error.BrokenPipe,
            error.WouldBlock => error.WouldBlock,
            error.TimedOut => error.TimedOut,
            error.Busy => error.Busy,
            else => error.IoError,
        };
    }

    fn stat(node: *Vnode) vnode.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *Vnode) void {
        const self: *Socket = @fieldParentPtr("node", node);
        if (self.routing()) |ep| ep.release();
        if (self.localEndpoint()) |ep| ep.release();
        if (self.asDatagram()) |d| d.release();
        if (self.asDatagram6()) |d| d.release();
        if (self.binding) |binding| binding.release();
        if (self.stream) |stream| stream.header.release();
        self.allocator.destroy(self);
    }
};
