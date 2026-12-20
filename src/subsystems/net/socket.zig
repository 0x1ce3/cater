//! Layer 3 anonymous IPv4 sockets. A VFS reference pins the TCP stream or
//! UDP binding across dup, fork and blocking I/O. The rank-3 lock guards TCP
//! publication only. The interface mutex serializes UDP binding and I/O.

const std = @import("std");
const net = @import("mod.zig");
const udp = @import("udp.zig");
const vnode = @import("../vfs/vnode.zig");
const FileObject = @import("../vfs/file_object.zig").FileObject;
const posix = @import("../../abi/posix.zig");
const IrqSpinLock = @import("../../ke/sync/spinlock.zig").IrqSpinLock;
const Vnode = vnode.Vnode;
const VfsError = vnode.VfsError;

/// The socket type is immutable. Transport storage is allocated lazily.
pub const Socket = struct {
    node: Vnode,
    allocator: std.mem.Allocator,
    lock: IrqSpinLock = IrqSpinLock.init(.object_handle),
    connecting: bool = false,
    stream: ?*net.TcpStream = null,
    datagram: ?net.Datagram = null,
    receive_timeout: std.atomic.Value(u64),

    const ops = vnode.VnodeOps{
        .read = read,
        .write = write,
        .stat = stat,
        .destroy = destroy,
    };

    /// Creates an anonymous read/write file. CLOEXEC belongs to the fd slot.
    pub fn create(allocator: std.mem.Allocator, is_datagram: bool) !*FileObject {
        const socket = try allocator.create(Socket);
        socket.* = .{
            .node = Vnode.init(.socket, 0o600, &ops),
            .allocator = allocator,
            .receive_timeout = .init(if (is_datagram) net.timeout_us else net.stream_timeout_us),
            .datagram = if (is_datagram) .{} else null,
        };
        defer socket.node.release();
        return FileObject.create(allocator, &socket.node, posix.O_RDWR);
    }

    /// Borrows the socket for the lifetime of a retained file description.
    pub fn fromFile(file: *FileObject) ?*Socket {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// Borrows UDP state for the lifetime of the retained file.
    pub fn asDatagram(self: *Socket) ?*net.Datagram {
        return if (self.datagram) |*d| d else null;
    }

    /// Reserves a single active open across aliases, without holding a
    /// descriptor or vnode lock across ARP, TCP or scheduler waits.
    pub fn connect(self: *Socket, address: u32, port: u16) !void {
        if (self.asDatagram() != null) return error.SocketOperationUnsupported;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            if (self.stream != null) return error.AlreadyConnected;
            if (self.connecting) return error.AlreadyConnecting;
            self.connecting = true;
        }
        const result = net.tcpConnect(address, port);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        self.connecting = false;
        self.stream = try result;
    }

    fn connected(self: *Socket) error{NotConnected}!*net.TcpStream {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return self.stream orelse error.NotConnected;
    }

    /// A retained file pins the immutable addresses after a successful open.
    pub fn endpoint(self: *Socket, peer: bool) !udp.Address {
        if (self.asDatagram()) |d| {
            if (peer) return error.NotConnected;
            return d.localAddress();
        }
        const stream = self.connected() catch {
            if (peer) return error.NotConnected;
            return .{ .ip = 0, .port = 0 };
        };
        const flow = &stream.flow;
        if (peer) return .{ .ip = flow.client.target, .port = flow.client.port };
        return .{ .ip = flow.source, .port = flow.client.local };
    }

    /// A user copy must complete before TCP consumes its reserved prefix.
    pub fn readInto(self: *Socket, size: usize, context: anytype, comptime deliver: anytype) !usize {
        const stream = try self.connected();
        return stream.read(size, self.receive_timeout.load(.monotonic), context, deliver);
    }

    /// Disable one or both stream directions for all aliases of this socket.
    pub fn shutdown(self: *Socket, how: u64) !void {
        if (self.asDatagram() != null) return error.NotConnected;
        if (how > posix.SHUT_RDWR) return error.InvalidArgument;
        const stream = try self.connected();
        if (how != posix.SHUT_WR) try stream.shutdownRead();
        if (how != posix.SHUT_RD) _ = try stream.write(null);
    }

    fn copy(buf: []u8, data: []const u8) error{}!void {
        @memcpy(buf[0..data.len], data);
    }

    fn copyPacket(buf: []u8, _: udp.Address, data: []const u8) error{}!void {
        return copy(buf, data[0..@min(buf.len, data.len)]);
    }

    fn read(node: *Vnode, _: u64, buf: []u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
        if (self.asDatagram()) |d| {
            const n = d.receive(false, false, self.receive_timeout.load(.monotonic), buf, copyPacket) catch |err| return ioError(err);
            return @min(n, buf.len);
        }
        return self.readInto(buf.len, buf, copy) catch |err| return ioError(err);
    }

    fn write(node: *Vnode, _: u64, data: []const u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
        if (self.asDatagram() != null) return error.DestinationRequired;
        const stream = self.connected() catch return error.BrokenPipe;
        return stream.write(data) catch |err| return ioError(err);
    }

    fn ioError(err: anyerror) VfsError {
        return switch (err) {
            error.NotConnected => error.NotConnected,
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
        if (self.asDatagram()) |d| d.release();
        if (self.stream) |stream| stream.header.release();
        self.allocator.destroy(self);
    }
};
