//! Layer 4 Linux socket creation, naming, options and lifetime operations.
//! A retained file pins the transport across validation and sleeping calls.
//! No socket lock crosses a userspace copy.

const std = @import("std");
const mem = std.mem;
const mm_usercopy = @import("../mm/usercopy.zig");
const posix = @import("../abi/posix.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const Socket = @import("../subsystems/net/socket.zig").Socket;
const links = @import("../abi/net_link.zig");
const nl = @import("../abi/netlink.zig");
const datagram = @import("../subsystems/net/udp.zig");
const Address = datagram.Address;
const Address6 = @import("../subsystems/net/udp6.zig").Address;
const groups = @import("../subsystems/net/ip_group.zig");
const ip_options = @import("../subsystems/net/ip_options.zig");
const common = @import("posix_common.zig");
const mapError = common.mapError;
const castFd = common.castFd;
const negErrno = posix.negErrno;
const mm_slab = @import("../mm/slab.zig");

/// Manage a socket independently of the scalar and vector I/O path.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    return switch (nr) {
        posix.Sys.socketpair => socketPair(proc, args),
        posix.Sys.socket => sysSocket(proc, args[0], args[1], args[2]),
        posix.Sys.getsockname, posix.Sys.getpeername, posix.Sys.getsockopt, posix.Sys.setsockopt => sysSocketInfo(proc, nr, args),
        posix.Sys.bind, posix.Sys.listen, posix.Sys.accept, posix.Sys.accept4 => sysServer(proc, nr, args),
        posix.Sys.connect => sysConnect(proc, args[0], args[1], args[2]),
        posix.Sys.shutdown => sysShutdown(proc, args[0], args[1]),
        else => unreachable,
    };
}

fn socketPair(proc: *Process, args: [6]u64) i64 {
    if (args[0] != posix.AF_UNIX) return negErrno(.EAFNOSUPPORT);
    if (args[2] != 0) return negErrno(.EPROTONOSUPPORT);
    const allowed: u64 = 0xf | posix.SOCK_NONBLOCK | posix.SOCK_CLOEXEC;
    if (args[1] & ~allowed != 0) return negErrno(.EINVAL);
    const kind: u32 = @intCast(args[1] & 0xf);
    if (kind != posix.SOCK_STREAM and kind != posix.SOCK_DGRAM and kind != posix.SOCK_SEQPACKET) return negErrno(.ESOCKTNOSUPPORT);
    const owner = posix.Ucred{ .pid = @intCast(proc.pid) };
    const files = Socket.createPair(mm_slab.allocator(), kind, args[1] & posix.SOCK_NONBLOCK != 0, owner) catch |err| return mapError(err);
    defer for (files) |file| file.release();
    return common.publishPair(proc, args[3], files, args[1] & posix.SOCK_CLOEXEC != 0) catch |err| mapError(err);
}

fn sysSocket(proc: *Process, domain: u64, kind: u64, protocol: u64) i64 {
    if (domain != posix.AF_INET and domain != posix.AF_INET6 and domain != posix.AF_UNIX and domain != posix.AF_NETLINK) return negErrno(.EAFNOSUPPORT);
    const type_mask: u64 = 0xf;
    if (kind & ~(type_mask | posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    if (domain == posix.AF_NETLINK) {
        if (protocol != posix.NETLINK_ROUTE) return negErrno(.EPROTONOSUPPORT);
        const route_kind: u32 = @intCast(kind & type_mask);
        if (route_kind != posix.SOCK_RAW and route_kind != posix.SOCK_DGRAM) return negErrno(.ESOCKTNOSUPPORT);
        const file = Socket.createRouting(mm_slab.allocator(), route_kind, kind & posix.SOCK_NONBLOCK != 0) catch |err| return mapError(err);
        defer file.release();
        return proc.fd_table.allocFd(file, 0, kind & posix.SOCK_CLOEXEC != 0) catch |err| mapError(err);
    }
    if (domain == posix.AF_UNIX) {
        if (protocol != 0) return negErrno(.EPROTONOSUPPORT);
        const local_kind: u32 = @intCast(kind & type_mask);
        if (local_kind != posix.SOCK_STREAM and local_kind != posix.SOCK_DGRAM and local_kind != posix.SOCK_SEQPACKET)
            return negErrno(.ESOCKTNOSUPPORT);
        const file = Socket.createLocal(mm_slab.allocator(), local_kind, kind & posix.SOCK_NONBLOCK != 0) catch |err| return mapError(err);
        defer file.release();
        return proc.fd_table.allocFd(file, 0, kind & posix.SOCK_CLOEXEC != 0) catch |err| mapError(err);
    }
    const expected = switch (kind & type_mask) {
        posix.SOCK_STREAM => posix.IPPROTO_TCP,
        posix.SOCK_DGRAM => posix.IPPROTO_UDP,
        else => return negErrno(.ESOCKTNOSUPPORT),
    };
    if (protocol != 0 and protocol != expected) return negErrno(.EPROTONOSUPPORT);
    const file = Socket.create(mm_slab.allocator(), expected == posix.IPPROTO_UDP, domain == posix.AF_INET6) catch |err| return mapError(err);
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
    if (socket.routing()) |ep| {
        const name = readRouting(proc, address, len) catch |err| return mapError(err);
        ep.connect(name, proc.pid) catch |err| return mapError(err);
        return 0;
    }
    if (socket.localEndpoint()) |ep| {
        const name = readLocal(proc, address, len, ep.kind == posix.SOCK_DGRAM) catch |err| return mapError(err);
        const cwd = proc.retainCwd();
        defer if (cwd) |dir| dir.release();
        ep.connect(name, cwd, .{ .pid = @intCast(proc.pid) }) catch |err| return mapError(err);
        return 0;
    }
    if (socket.isIpv6()) {
        const peer = readAddress6(proc, address, len, socket.isDatagram()) catch |err| return mapError(err);
        socket.connect6(peer) catch |err| return mapError(err);
        return 0;
    }
    const peer = (readPeer(proc, address, len, socket.asDatagram() != null) catch |err| return mapError(err)) orelse {
        socket.asDatagram().?.connect(null) catch |err| return mapError(err);
        return 0;
    };
    socket.connect(peer.ip, peer.port) catch |err| return mapError(err);
    return 0;
}

/// Validate the complete Linux netlink address before reserving a port.
pub fn readRouting(proc: *Process, address: u64, len: u64) !nl.Address {
    if (len < @sizeOf(nl.Address) or len > 128) return error.InvalidArgument;
    const name = try mm_usercopy.readUserValue(nl.Address, proc.image.space, address);
    if (name.family != posix.AF_NETLINK) return error.AddressFamilyUnsupported;
    return name;
}

/// Decode a counted local address. Only a datagram connect may disconnect.
pub fn readLocal(proc: *Process, address: u64, len: u64, allow_disconnect: bool) !?posix.LocalAddress {
    var wire: [@sizeOf(posix.SockAddrUn)]u8 = undefined;
    if (len < 2 or len > wire.len) return error.InvalidArgument;
    try mm_usercopy.copyFromUser(proc.image.space, wire[0..len], address);
    if (allow_disconnect and mem.bytesToValue(u16, wire[0..2]) == posix.AF_UNSPEC) return null;
    return try posix.LocalAddress.decode(wire[0..len]);
}

/// Decode a complete IPv4 socket address.
pub fn readAddress(proc: *Process, address: u64, len: u64) !Address {
    return (try readPeer(proc, address, len, false)).?;
}

fn readPeer(proc: *Process, address: u64, len: u64, allow_disconnect: bool) !?Address {
    // A family-only AF_UNSPEC address disconnects an IPv4 datagram socket.
    if (len < 2 or len > 128 or (!allow_disconnect and len < @sizeOf(posix.SockAddrIn))) return error.InvalidArgument;
    var storage: [128]u8 = undefined;
    try mm_usercopy.copyFromUser(proc.image.space, storage[0..len], address);
    if (allow_disconnect and mem.bytesToValue(u16, storage[0..2]) == posix.AF_UNSPEC) return null;
    if (len < @sizeOf(posix.SockAddrIn)) return error.InvalidArgument;
    const peer = mem.bytesToValue(posix.SockAddrIn, storage[0..@sizeOf(posix.SockAddrIn)]);
    if (peer.sin_family != posix.AF_INET) return error.AddressFamilyUnsupported;
    return .{ .ip = peer.addressValue(), .port = peer.portValue() };
}

/// Snapshot sockaddr_in6 once. The original 24-byte form omits the
/// scope field. AF_UNSPEC alone is sufficient for a UDP disconnect.
pub fn readAddress6(proc: *Process, address: u64, len: u64, allow_disconnect: bool) !?Address6 {
    if (len < 2 or len > 128) return error.InvalidArgument;
    var storage: [128]u8 = @splat(0);
    try mm_usercopy.copyFromUser(proc.image.space, storage[0..len], address);
    const family = mem.bytesToValue(u16, storage[0..2]);
    if (allow_disconnect and family == posix.AF_UNSPEC) return null;
    if (family != posix.AF_INET6) return error.AddressFamilyUnsupported;
    if (len < @offsetOf(posix.SockAddrIn6, "sin6_scope_id")) return error.InvalidArgument;
    const peer = mem.bytesToValue(posix.SockAddrIn6, storage[0..@sizeOf(posix.SockAddrIn6)]);
    return .{
        .ip = peer.sin6_addr,
        .port = peer.portValue(),
        .scope = if (len >= @sizeOf(posix.SockAddrIn6) and peer.sin6_addr.scoped()) peer.sin6_scope_id else 0,
    };
}

/// Publish a source address and the full size even on truncation.
pub fn writeAddress(proc: *Process, addr_va: u64, len_va: u64, address: Address) !void {
    const space = proc.image.space;
    const addr = posix.SockAddrIn.init(address.ip, address.port);
    try writeName(space, addr_va, len_va, mem.asBytes(&addr));
}

/// Report the full address length after copying the prefix that fits.
pub fn writeName(space: *@import("../mm/address_space.zig").AddressSpace, addr_va: u64, len_va: u64, name: []const u8) !void {
    const capacity = try mm_usercopy.readUserValue(i32, space, len_va);
    if (capacity < 0) return error.InvalidArgument;
    const len: u32 = @intCast(name.len);
    const size = @min(@as(u32, @intCast(capacity)), len);
    if (size != 0) try mm_usercopy.copyToUser(space, addr_va, name[0..size]);
    // The output length reports the full address even on truncation.
    try mm_usercopy.writeUserValue(u32, space, len_va, &len);
}

fn sysSocketInfo(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const local = socket.localEndpoint();
    const routing = socket.routing();
    if (nr == posix.Sys.getsockname or nr == posix.Sys.getpeername) {
        if (routing) |ep| {
            const name = ep.addressOf(nr == posix.Sys.getpeername);
            writeName(proc.image.space, args[1], args[2], mem.asBytes(&name)) catch |err| return mapError(err);
            return 0;
        }
        if (local) |ep| {
            const name = ep.address(nr == posix.Sys.getpeername) catch |err| return mapError(err);
            writeName(proc.image.space, args[1], args[2], name.bytes()) catch |err| return mapError(err);
            return 0;
        }
        if (socket.isIpv6()) {
            const endpoint = socket.endpoint6(nr == posix.Sys.getpeername) catch |err| return mapError(err);
            const name = endpoint.name();
            writeName(proc.image.space, args[1], args[2], mem.asBytes(&name)) catch |err| return mapError(err);
            return 0;
        }
        const address = socket.endpoint(nr == posix.Sys.getpeername) catch |err| return mapError(err);
        writeAddress(proc, args[1], args[2], address) catch |err| return mapError(err);
        return 0;
    }
    if (args[1] == posix.SOL_SOCKET and (args[2] == posix.SO_BINDTODEVICE or args[2] == posix.SO_BINDTOIFINDEX)) {
        if (local != null or routing != null) return negErrno(.ENOPROTOOPT);
        deviceOption(proc, nr, args, socket) catch |err| return mapError(err);
        return 0;
    }
    if (socket.isIpv6() and !socket.isDatagram() and args[1] == posix.IPPROTO_IPV6) {
        const setting = nr == posix.Sys.setsockopt;
        const value: i32 = switch (args[2]) {
            posix.IPV6_V6ONLY => blk: {
                if (setting) {
                    if (args[4] < @sizeOf(i32) or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
                    const flag = mm_usercopy.readUserValue(i32, proc.image.space, args[3]) catch |err| return mapError(err);
                    socket.setStreamV6Only(flag) catch |err| return mapError(err);
                }
                break :blk 1;
            },
            posix.IPV6_MTU => if (setting) return negErrno(.EINVAL) else socket.streamMtu6() catch |err| return mapError(err),
            else => return negErrno(.ENOPROTOOPT),
        };
        if (!setting) writeOption(proc, args[3], args[4], mem.asBytes(&value)) catch |err| return mapError(err);
        return 0;
    }
    if (socket.isDatagram()) {
        const v6 = socket.isIpv6();
        const handled = if (v6) groupOption6(proc, nr, args, socket) else groupOption(proc, nr, args, socket);
        if (handled catch |err| return mapError(err)) return 0;
        const lookup = if (v6) ip_options.Option.lookup6(args[1], args[2]) else ip_options.Option.lookup(args[1], args[2]);
        if (lookup) |option| {
            if (nr == posix.Sys.setsockopt) {
                if (args[4] == 0 or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
                const value: i32 = if (args[4] >= @sizeOf(i32))
                    mm_usercopy.readUserValue(i32, proc.image.space, args[3]) catch |err| return mapError(err)
                else if (args[1] == posix.IPPROTO_IP)
                    mm_usercopy.readUserValue(u8, proc.image.space, args[3]) catch |err| return mapError(err)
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
    const space = proc.image.space;
    if (nr == posix.Sys.setsockopt) {
        if (args[2] == posix.SO_PASSCRED and local != null) {
            if (args[4] < @sizeOf(i32) or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
            const value = mm_usercopy.readUserValue(i32, space, args[3]) catch |err| return mapError(err);
            socket.pass_credentials.store(value != 0, .monotonic);
            return 0;
        }
        const setting = if (args[2] == posix.SO_RCVTIMEO) &socket.receive_timeout else if (args[2] == posix.SO_SNDTIMEO and local != null) &socket.send_timeout else return negErrno(.ENOPROTOOPT);
        if (args[4] < @sizeOf(posix.Timeval) or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
        const value = mm_usercopy.readUserValue(posix.Timeval, space, args[3]) catch |err| return mapError(err);
        setting.store(value.toMicros() catch return negErrno(.EINVAL), .monotonic);
        return 0;
    }
    const kind = socket.socketType();
    const domain: u32 = if (routing != null) posix.AF_NETLINK else if (local != null) posix.AF_UNIX else if (socket.isIpv6()) posix.AF_INET6 else posix.AF_INET;
    const protocol: u32 = if (local != null or routing != null) 0 else if (socket.isDatagram()) posix.IPPROTO_UDP else posix.IPPROTO_TCP;
    const passcred: u32 = @intFromBool(socket.pass_credentials.load(.monotonic));
    const send_timeout = posix.Timeval.fromMicros(socket.send_timeout.load(.monotonic));
    const timeout = posix.Timeval.fromMicros(socket.receive_timeout.load(.monotonic));
    const listening: u32 = @intFromBool(args[2] == posix.SO_ACCEPTCONN and socket.isListening());
    var pending: u32 = 0;
    if (args[2] == posix.SO_ERROR) {
        if (socket.takeError()) |err| pending = @intCast(-mapError(err));
    }
    const credentials = if (local != null and args[2] == posix.SO_PEERCRED) local.?.peerCredentials() else null;
    const value: []const u8 = switch (args[2]) {
        posix.SO_ERROR => mem.asBytes(&pending),
        posix.SO_ACCEPTCONN => mem.asBytes(&listening),
        posix.SO_TYPE => mem.asBytes(&kind),
        posix.SO_DOMAIN => mem.asBytes(&domain),
        posix.SO_PROTOCOL => mem.asBytes(&protocol),
        posix.SO_PEERCRED => if (credentials) |*value| mem.asBytes(value) else return negErrno(.ENOPROTOOPT),
        posix.SO_PASSCRED => if (local != null) mem.asBytes(&passcred) else return negErrno(.ENOPROTOOPT),
        posix.SO_SNDTIMEO => if (local != null) mem.asBytes(&send_timeout) else return negErrno(.ENOPROTOOPT),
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

// Decode all three Linux interface selector layouts before taking the
// network mutex. A failed copy must never change an existing membership.
fn groupOption(proc: *Process, nr: u64, args: [6]u64, socket: *Socket) !bool {
    const level = args[1];
    const name = args[2];
    const value = args[3];
    const length = args[4];
    const ip_level = level == posix.IPPROTO_IP;
    const special = ip_level and (name == posix.IP_MULTICAST_IF or name == posix.IP_ADD_MEMBERSHIP or name == posix.IP_DROP_MEMBERSHIP);
    if (!special and (groups.Settings{}).get(level, name) == null) return false;
    const d = socket.asDatagram() orelse return false;
    const space = proc.image.space;
    if (nr == posix.Sys.getsockopt) {
        const settings = try d.groupSettings();
        if (special) {
            if (name != posix.IP_MULTICAST_IF) return false;
            const answer = mem.nativeToBig(u32, settings.output.address);
            try writeOption(proc, value, length, mem.asBytes(&answer));
        } else {
            const answer = settings.get(level, name).?;
            const byte = ip_level and try mm_usercopy.readUserValue(i32, space, length) < @sizeOf(i32);
            try writeOption(proc, value, length, if (byte) mem.asBytes(&answer)[0..1] else mem.asBytes(&answer));
        }
        return true;
    }
    if (length == 0 or length > std.math.maxInt(i32)) return error.InvalidArgument;
    if (special) {
        var request: posix.IpMreqn = .{};
        if (length >= @sizeOf(posix.IpMreqn)) {
            request = try mm_usercopy.readUserValue(posix.IpMreqn, space, value);
        } else if (length >= @sizeOf(posix.IpMreq)) {
            const short = try mm_usercopy.readUserValue(posix.IpMreq, space, value);
            request.imr_multiaddr = short.imr_multiaddr;
            request.imr_address = short.imr_interface;
        } else if (name == posix.IP_MULTICAST_IF and length >= @sizeOf(u32)) {
            request.imr_address = try mm_usercopy.readUserValue(u32, space, value);
        } else return error.InvalidArgument;
        const selector = groups.Interface{
            .address = mem.bigToNative(u32, request.imr_address),
            .index = request.imr_ifindex,
        };
        if (name == posix.IP_MULTICAST_IF)
            try d.setGroupInterface(selector)
        else
            try d.membership(mem.bigToNative(u32, request.imr_multiaddr), selector, name == posix.IP_ADD_MEMBERSHIP);
    } else {
        const scalar: i32 = if (length >= @sizeOf(i32))
            try mm_usercopy.readUserValue(i32, space, value)
        else if (ip_level)
            try mm_usercopy.readUserValue(u8, space, value)
        else
            return error.InvalidArgument;
        try d.setGroupOption(level, name, scalar);
    }
    return true;
}

fn groupOption6(proc: *Process, nr: u64, args: [6]u64, socket: *Socket) !bool {
    const d = socket.asDatagram6().?;
    const level = args[1];
    const name = args[2];
    const setting = nr == posix.Sys.setsockopt;
    if (level == posix.IPPROTO_IPV6 and (name == posix.IPV6_JOIN_GROUP or name == posix.IPV6_LEAVE_GROUP)) {
        if (!setting) return false;
        if (args[4] < @sizeOf(posix.Ipv6Mreq) or args[4] > std.math.maxInt(i32)) return error.InvalidArgument;
        const request = try mm_usercopy.readUserValue(posix.Ipv6Mreq, proc.image.space, args[3]);
        try d.membership6(request, name == posix.IPV6_JOIN_GROUP);
        return true;
    }
    if (level == posix.IPPROTO_IPV6) {
        switch (name) {
            posix.IPV6_MULTICAST_IF, posix.IPV6_MULTICAST_HOPS, posix.IPV6_MULTICAST_LOOP, posix.IPV6_MULTICAST_ALL, posix.IPV6_V6ONLY, posix.IPV6_MTU => {},
            else => return false,
        }
    } else if (level != posix.SOL_SOCKET or name != posix.SO_REUSEADDR) return false;
    if (setting and (args[4] < @sizeOf(i32) or args[4] > std.math.maxInt(i32))) return error.InvalidArgument;
    const value = if (setting) try mm_usercopy.readUserValue(i32, proc.image.space, args[3]) else null;
    const result = (try d.option6(level, name, value)) orelse return false;
    if (!setting) try writeOption(proc, args[3], args[4], mem.asBytes(&result));
    return true;
}

// The string form includes a terminating NUL on output. Linux requires
// IFNAMSIZ of output capacity only when there is a current binding.
fn deviceOption(proc: *Process, nr: u64, args: [6]u64, socket: *Socket) !void {
    const by_name = args[2] == posix.SO_BINDTODEVICE;
    const space = proc.image.space;
    var name: [links.name_size]u8 = @splat(0);
    if (nr == posix.Sys.setsockopt) {
        if (args[4] > std.math.maxInt(i32)) return error.InvalidArgument;
        var index: u32 = 0;
        if (by_name) {
            const n = @min(args[4], name.len - 1);
            if (n != 0) try mm_usercopy.copyFromUser(space, name[0..n], args[3]);
            if (name[0] != 0) index = links.lookup(mem.sliceTo(&name, 0)) orelse return error.NoDevice;
        } else {
            if (args[4] < @sizeOf(i32)) return error.InvalidArgument;
            const id = try mm_usercopy.readUserValue(i32, space, args[3]);
            index = std.math.cast(u32, id) orelse return error.InvalidArgument;
        }
        _ = try socket.device(index);
        return;
    }
    const id = try socket.device(null);
    if (!by_name) return writeOption(proc, args[3], args[4], mem.asBytes(&id));
    const capacity = try mm_usercopy.readUserValue(i32, space, args[4]);
    if (capacity < 0) return error.InvalidArgument;
    var len: u32 = 0;
    if (id != 0) {
        if (capacity < name.len) return error.InvalidArgument;
        const text = links.name(id) orelse return error.NoDevice;
        @memcpy(name[0..text.len], text);
        len = @intCast(text.len + 1);
        try mm_usercopy.copyToUser(space, args[3], name[0..len]);
    }
    try mm_usercopy.writeUserValue(u32, space, args[4], &len);
}

fn writeOption(proc: *Process, addr: u64, len: u64, value: []const u8) !void {
    const space = proc.image.space;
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
    if (socket.routing()) |ep| {
        if (nr != posix.Sys.bind) return negErrno(.EOPNOTSUPP);
        const name = readRouting(proc, args[1], args[2]) catch |err| return mapError(err);
        ep.bind(name, proc.pid) catch |err| return mapError(err);
        return 0;
    }
    if (nr == posix.Sys.bind) {
        if (socket.localEndpoint()) |ep| {
            const name = (readLocal(proc, args[1], args[2], false) catch |err| return mapError(err)).?;
            const cwd = proc.retainCwd();
            defer if (cwd) |dir| dir.release();
            ep.bind(name, cwd, 0o777 & ~proc.creation_mask.load(.monotonic)) catch |err| return mapError(err);
            return 0;
        }
        if (socket.isIpv6()) {
            const name = (readAddress6(proc, args[1], args[2], false) catch |err| return mapError(err)).?;
            socket.bind6(name) catch |err| return mapError(err);
            return 0;
        }
        const local = readAddress(proc, args[1], args[2]) catch |err| return mapError(err);
        socket.bind(local) catch |err| return mapError(err);
        return 0;
    }
    if (nr == posix.Sys.listen) {
        if (socket.localEndpoint()) |ep| {
            ep.listen(args[1], .{ .pid = @intCast(proc.pid) }) catch |err| return mapError(err);
            return 0;
        }
        socket.listen(args[1]) catch |err| return mapError(err);
        return 0;
    }
    const flags = if (nr == posix.Sys.accept4) args[3] else 0;
    if (flags & ~@as(u64, posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    if (args[1] != 0) {
        const len = mm_usercopy.readUserValue(i32, proc.image.space, args[2]) catch |err| return mapError(err);
        if (len < 0) return negErrno(.EINVAL);
    }
    return acceptSocket(proc, socket, args[1], args[2], flags) catch |err| mapError(err);
}

const PeerCopy = struct {
    proc: *Process,
    address: u64,
    length: u64,

    fn deliver(self: PeerCopy, name: []const u8) !void {
        if (self.address != 0) try writeName(self.proc.image.space, self.address, self.length, name);
    }
};

// Reserve before dequeuing so EMFILE leaves the connection available. The
// descriptor becomes visible only after the peer copy has succeeded.
fn acceptSocket(proc: *Process, socket: *Socket, address: u64, length: u64, flags: u64) !i64 {
    const fd = try proc.fd_table.reserveFd();
    errdefer proc.fd_table.finishReservation(fd, null, false);
    const endpoint = socket.localEndpoint();
    const child = if (endpoint) |ep|
        try ep.accept(PeerCopy{ .proc = proc, .address = address, .length = length }, PeerCopy.deliver)
    else
        try socket.accept();
    defer child.release();
    if (address != 0 and endpoint == null) {
        const accepted = Socket.fromFile(child).?;
        if (accepted.isIpv6()) {
            const name = (try accepted.endpoint6(true)).name();
            try writeName(proc.image.space, address, length, mem.asBytes(&name));
        } else try writeAddress(proc, address, length, try accepted.endpoint(true));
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
    if (socket.routing() != null) return negErrno(.EOPNOTSUPP);
    socket.shutdown(how) catch |err| return mapError(err);
    return 0;
}
