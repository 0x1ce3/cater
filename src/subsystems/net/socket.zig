//! Layer 3 anonymous IPv4 stream sockets. The VFS file reference pins the
//! socket and its one connected TCP stream across dup, fork and blocking I/O.
//! The rank-3 lock guards publication only. No network call holds that lock.

const std = @import("std");
const net = @import("mod.zig");
const vnode = @import("../vfs/vnode.zig");
const FileObject = @import("../vfs/file_object.zig").FileObject;
const posix = @import("../../abi/posix.zig");
const IrqSpinLock = @import("../../ke/sync/spinlock.zig").IrqSpinLock;
const Vnode = vnode.Vnode;
const VfsError = vnode.VfsError;

/// An unconnected socket occupies only a file descriptor and this vnode.
/// Connection ownership never moves after successful publication.
pub const Socket = struct {
    node: Vnode,
    allocator: std.mem.Allocator,
    lock: IrqSpinLock = IrqSpinLock.init(.object_handle),
    connecting: bool = false,
    stream: ?*net.TcpStream = null,

    const ops = vnode.VnodeOps{
        .read = read,
        .write = write,
        .stat = stat,
        .destroy = destroy,
    };

    /// Creates an anonymous read/write file. CLOEXEC belongs to the fd slot.
    pub fn create(allocator: std.mem.Allocator) !*FileObject {
        const socket = try allocator.create(Socket);
        socket.* = .{
            .node = Vnode.init(.socket, 0o600, &ops),
            .allocator = allocator,
        };
        defer socket.node.release();
        return FileObject.create(allocator, &socket.node, posix.O_RDWR);
    }

    /// Borrows the socket for the lifetime of a retained file description.
    pub fn fromFile(file: *FileObject) ?*Socket {
        if (file.vnode.ops != &ops) return null;
        return @fieldParentPtr("node", file.vnode);
    }

    /// Reserves a single active open across aliases, without holding a
    /// descriptor or vnode lock across ARP, TCP or scheduler waits.
    pub fn connect(self: *Socket, address: u32, port: u16) !void {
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

    /// A user copy must complete before TCP consumes its reserved prefix.
    pub fn readInto(self: *Socket, size: usize, context: anytype, comptime deliver: anytype) !usize {
        const stream = try self.connected();
        return stream.read(size, context, deliver);
    }

    /// Disable one or both stream directions for all aliases of this socket.
    pub fn shutdown(self: *Socket, how: u64) !void {
        if (how > posix.SHUT_RDWR) return error.InvalidArgument;
        const stream = try self.connected();
        if (how != posix.SHUT_WR) try stream.shutdownRead();
        if (how != posix.SHUT_RD) _ = try stream.write(null);
    }

    fn copy(buf: []u8, data: []const u8) error{}!void {
        @memcpy(buf[0..data.len], data);
    }

    fn read(node: *Vnode, _: u64, buf: []u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
        return self.readInto(buf.len, buf, copy) catch |err| return ioError(err);
    }

    fn write(node: *Vnode, _: u64, data: []const u8) VfsError!usize {
        const self: *Socket = @fieldParentPtr("node", node);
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
        if (self.stream) |stream| stream.header.release();
        self.allocator.destroy(self);
    }
};
