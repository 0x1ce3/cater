//! Layer 4 Linux socket creation, naming, options and lifetime operations.
//! A retained file pins the transport across validation and sleeping calls.
//! No socket lock crosses a userspace copy.

const std = @import("std");
const mem = std.mem;
const mm_usercopy = @import("../mm/usercopy.zig");
const posix = @import("../abi/posix.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const Socket = @import("../subsystems/net/socket.zig").Socket;
const datagram = @import("../subsystems/net/udp.zig");
const Address = datagram.Address;
const ip_options = @import("../subsystems/net/ip_options.zig");
const common = @import("posix_common.zig");
const mapError = common.mapError;
const castFd = common.castFd;
const negErrno = posix.negErrno;
const mm_slab = @import("../mm/slab.zig");

/// Manage a socket independently of the scalar and vector I/O path.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        posix.Sys.socket => sysSocket(proc, args[0], args[1], args[2]),
        posix.Sys.getsockname, posix.Sys.getpeername, posix.Sys.getsockopt, posix.Sys.setsockopt => sysSocketInfo(proc, nr, args),
        posix.Sys.bind, posix.Sys.listen, posix.Sys.accept, posix.Sys.accept4 => sysServer(proc, nr, args),
        posix.Sys.connect => sysConnect(proc, args[0], args[1], args[2]),
        posix.Sys.shutdown => sysShutdown(proc, args[0], args[1]),
        else => unreachable,
    };
}

fn sysSocket(proc: *Process, domain: u64, kind: u64, protocol: u64) i64 {
    if (domain != posix.AF_INET) return negErrno(.EAFNOSUPPORT);
    const type_mask: u64 = 0xf;
    if (kind & ~(type_mask | posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    const expected = switch (kind & type_mask) {
        posix.SOCK_STREAM => posix.IPPROTO_TCP,
        posix.SOCK_DGRAM => posix.IPPROTO_UDP,
        else => return negErrno(.ESOCKTNOSUPPORT),
    };
    if (protocol != 0 and protocol != expected) return negErrno(.EPROTONOSUPPORT);
    const file = Socket.create(mm_slab.allocator(), expected == posix.IPPROTO_UDP) catch |err| return mapError(err);
    defer file.release();
    Socket.fromFile(file).?.nonblocking.store(kind & posix.SOCK_NONBLOCK != 0, .monotonic);
    const fd = proc.fd_table.allocFd(file, 0, kind & posix.SOCK_CLOEXEC != 0) catch |err| return mapError(err);
    return @intCast(fd);
}

fn sysConnect(proc: *Process, fd_raw: u64, address: u64, len: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const peer = (readPeer(proc, address, len, socket.asDatagram() != null) catch |err| return mapError(err)) orelse {
        socket.asDatagram().?.connect(null) catch |err| return mapError(err);
        return 0;
    };
    socket.connect(peer.ip, peer.port) catch |err| return mapError(err);
    return 0;
}

/// Decode a complete IPv4 socket address.
pub fn readAddress(proc: *Process, address: u64, len: u64) !Address {
    return (try readPeer(proc, address, len, false)).?;
}

fn readPeer(proc: *Process, address: u64, len: u64, allow_disconnect: bool) !?Address {
    // A family-only AF_UNSPEC address disconnects an IPv4 datagram socket.
    if (len < 2 or len > 128 or (!allow_disconnect and len < @sizeOf(posix.SockAddrIn))) return error.InvalidArgument;
    var storage: [128]u8 = undefined;
    try mm_usercopy.copyFromUser(proc.address_space, storage[0..len], address);
    if (allow_disconnect and mem.bytesToValue(u16, storage[0..2]) == posix.AF_UNSPEC) return null;
    if (len < @sizeOf(posix.SockAddrIn)) return error.InvalidArgument;
    const peer = mem.bytesToValue(posix.SockAddrIn, storage[0..@sizeOf(posix.SockAddrIn)]);
    if (peer.sin_family != posix.AF_INET) return error.AddressFamilyUnsupported;
    return .{ .ip = peer.addressValue(), .port = peer.portValue() };
}

/// Publish a source address and the full size even on truncation.
pub fn writeAddress(proc: *Process, addr_va: u64, len_va: u64, address: Address) !void {
    const space = proc.address_space;
    const capacity = try mm_usercopy.readUserValue(i32, space, len_va);
    if (capacity < 0) return error.InvalidArgument;
    const addr = posix.SockAddrIn.init(address.ip, address.port);
    const len: u32 = @sizeOf(posix.SockAddrIn);
    const size = @min(@as(u32, @intCast(capacity)), len);
    if (size != 0) try mm_usercopy.copyToUser(space, addr_va, mem.asBytes(&addr)[0..size]);
    // The output length reports the full address even on truncation.
    try mm_usercopy.writeUserValue(u32, space, len_va, &len);
}

fn sysSocketInfo(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (nr == posix.Sys.getsockname or nr == posix.Sys.getpeername) {
        const address = socket.endpoint(nr == posix.Sys.getpeername) catch |err| return mapError(err);
        writeAddress(proc, args[1], args[2], address) catch |err| return mapError(err);
        return 0;
    }
    if (socket.asDatagram() != null) {
        if (ip_options.Option.lookup(args[1], args[2])) |option| {
            if (nr == posix.Sys.setsockopt) {
                if (args[4] == 0 or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
                const value: i32 = if (args[4] >= @sizeOf(i32))
                    mm_usercopy.readUserValue(i32, proc.address_space, args[3]) catch |err| return mapError(err)
                else if (args[1] == posix.IPPROTO_IP)
                    mm_usercopy.readUserValue(u8, proc.address_space, args[3]) catch |err| return mapError(err)
                else
                    return negErrno(.EINVAL);
                socket.setIpOption(option, value) catch |err| return mapError(err);
            } else {
                const value = socket.ipOptions().get(option);
                writeOption(proc, args[3], args[4], mem.asBytes(&value)) catch |err| return mapError(err);
            }
            return 0;
        }
    }
    if (args[1] != posix.SOL_SOCKET) return negErrno(.ENOPROTOOPT);
    const space = proc.address_space;
    if (nr == posix.Sys.setsockopt) {
        if (args[2] != posix.SO_RCVTIMEO) return negErrno(.ENOPROTOOPT);
        if (args[4] < @sizeOf(posix.Timeval) or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
        const value = mm_usercopy.readUserValue(posix.Timeval, space, args[3]) catch |err| return mapError(err);
        socket.receive_timeout.store(value.toMicros() catch return negErrno(.EINVAL), .monotonic);
        return 0;
    }
    const kind: u32 = if (socket.asDatagram() != null) posix.SOCK_DGRAM else posix.SOCK_STREAM;
    const timeout = posix.Timeval.fromMicros(socket.receive_timeout.load(.monotonic));
    const listening: u32 = @intFromBool(args[2] == posix.SO_ACCEPTCONN and socket.isListening());
    var pending: u32 = 0;
    if (args[2] == posix.SO_ERROR) {
        if (socket.takeError()) |err| pending = @intCast(-mapError(err));
    }
    const value: []const u8 = switch (args[2]) {
        posix.SO_ERROR => mem.asBytes(&pending),
        posix.SO_ACCEPTCONN => mem.asBytes(&listening),
        posix.SO_TYPE => mem.asBytes(&kind),
        posix.SO_RCVTIMEO => mem.asBytes(&timeout),
        else => return negErrno(.ENOPROTOOPT),
    };
    writeOption(proc, args[3], args[4], value) catch |err| {
        if (pending != 0) socket.finishError(false);
        return mapError(err);
    };
    if (pending != 0) socket.finishError(true);
    return 0;
}

fn writeOption(proc: *Process, addr: u64, len: u64, value: []const u8) !void {
    const space = proc.address_space;
    const capacity = try mm_usercopy.readUserValue(i32, space, len);
    if (capacity < 0) return error.InvalidArgument;
    const size: u32 = @intCast(@min(@as(u32, @intCast(capacity)), value.len));
    if (size != 0) try mm_usercopy.copyToUser(space, addr, value[0..size]);
    try mm_usercopy.writeUserValue(u32, space, len, &size);
}

fn sysServer(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (nr == posix.Sys.bind) {
        const local = readAddress(proc, args[1], args[2]) catch |err| return mapError(err);
        socket.bind(local) catch |err| return mapError(err);
        return 0;
    }
    if (nr == posix.Sys.listen) {
        socket.listen(args[1]) catch |err| return mapError(err);
        return 0;
    }
    const flags = if (nr == posix.Sys.accept4) args[3] else 0;
    if (flags & ~@as(u64, posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    if (args[1] != 0) {
        const len = mm_usercopy.readUserValue(i32, proc.address_space, args[2]) catch |err| return mapError(err);
        if (len < 0) return negErrno(.EINVAL);
    }
    return acceptSocket(proc, socket, args[1], args[2], flags) catch |err| mapError(err);
}

// Reserve before dequeuing so EMFILE leaves the connection available. The
// descriptor becomes visible only after the peer copy has succeeded.
fn acceptSocket(proc: *Process, socket: *Socket, address: u64, length: u64, flags: u64) !i64 {
    const fd = try proc.fd_table.reserveFd();
    errdefer proc.fd_table.finishReservation(fd, null, false);
    const child = try socket.accept();
    defer child.release();
    if (address != 0) {
        const peer = try Socket.fromFile(child).?.endpoint(true);
        try writeAddress(proc, address, length, peer);
    }
    Socket.fromFile(child).?.nonblocking.store(flags & posix.SOCK_NONBLOCK != 0, .monotonic);
    proc.fd_table.finishReservation(fd, child, flags & posix.SOCK_CLOEXEC != 0);
    return @intCast(fd);
}

fn sysShutdown(proc: *Process, fd_raw: u64, how: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    socket.shutdown(how) catch |err| return mapError(err);
    return 0;
}
