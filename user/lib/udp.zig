//! Userspace IPv4 datagram controls. Each syscall borrows caller storage
//! synchronously and keeps its own control records on the calling thread.

const std = @import("std");
const mem = std.mem;
const p = @import("cater_abi").posix;
const api = @import("posix.zig");

/// Per-message overrides. Omitted values use the socket defaults.
pub const SendOptions = struct {
    ttl: ?u8 = null,
    tos: ?u8 = null,
    source: ?p.InPktInfo = null,
};

/// Send one complete datagram to the connected peer or the supplied address.
pub fn send(fd: i32, peer: ?*const p.SockAddrIn, bytes: []const u8, options: SendOptions, flags: u32) i64 {
    var storage: [p.cmsg.space(i32) + p.cmsg.space(u8) + p.cmsg.space(p.InPktInfo)]u8 = undefined;
    var control = p.cmsg.Writer{ .bytes = &storage };
    if (options.ttl) |val| {
        const ttl: i32 = val;
        control.append(p.IPPROTO_IP, p.IP_TTL, mem.asBytes(&ttl));
    }
    if (options.tos) |tos| control.append(p.IPPROTO_IP, p.IP_TOS, mem.asBytes(&tos));
    if (options.source) |info| control.append(p.IPPROTO_IP, p.IP_PKTINFO, mem.asBytes(&info));
    const vector = [_]p.IoVec{p.IoVec.input(bytes)};
    var msg = p.MsgHdr.init(&vector);
    if (peer) |addr| {
        msg.msg_name = @intFromPtr(addr);
        msg.msg_namelen = @sizeOf(p.SockAddrIn);
    }
    msg.msg_control = @intFromPtr(&storage);
    msg.msg_controllen = control.used;
    return api.sendmsg(fd, &msg, flags);
}

/// Enable packet information on a private socket before sending or receiving.
pub fn enableInfo(fd: i32) i64 {
    const enabled: i32 = 1;
    for ([_]u32{ p.IP_PKTINFO, p.IP_RECVTTL, p.IP_RECVTOS, p.IP_RECVORIGDSTADDR }) |name| {
        const rc = api.setsockopt(fd, p.IPPROTO_IP, name, mem.asBytes(&enabled));
        if (rc < 0) return rc;
    }
    for ([_]u32{ p.SO_TIMESTAMPNS, p.SO_RXQ_OVFL }) |name| {
        const rc = api.setsockopt(fd, p.SOL_SOCKET, name, mem.asBytes(&enabled));
        if (rc < 0) return rc;
    }
    return 0;
}

/// Decoded receive fields. Missing options stay null and flags preserve truncation.
pub const Info = struct {
    peer: ?p.SockAddrIn = null,
    destination: ?p.SockAddrIn = null,
    packet: ?p.InPktInfo = null,
    ttl: ?i32 = null,
    tos: ?u8 = null,
    timestamp: ?p.Timespec = null,
    overflows: u32 = 0,
    flags: u32 = 0,

    fn decode(self: *Info, storage: []const u8) !void {
        var reader = p.cmsg.Reader{ .remaining = storage };
        while (try reader.next()) |item| {
            switch (item.level) {
                p.IPPROTO_IP => switch (item.kind) {
                    p.IP_PKTINFO => self.packet = try item.value(p.InPktInfo),
                    p.IP_ORIGDSTADDR => self.destination = try item.value(p.SockAddrIn),
                    p.IP_TTL => self.ttl = try item.value(i32),
                    p.IP_TOS => self.tos = try item.value(u8),
                    else => {},
                },
                p.SOL_SOCKET => switch (item.kind) {
                    p.SCM_TIMESTAMPNS, p.SO_TIMESTAMPNS_NEW => self.timestamp = try item.value(p.Timespec),
                    p.SCM_TIMESTAMP, p.SO_TIMESTAMP_NEW => {
                        const tv = try item.value(p.Timeval);
                        self.timestamp = .{ .tv_sec = tv.tv_sec, .tv_nsec = tv.tv_usec * 1000 };
                    },
                    p.SO_RXQ_OVFL => self.overflows = try item.value(u32),
                    else => {},
                },
                else => {},
            }
        }
    }
};

/// Receive a datagram and decode available records. Returns a count or negative errno.
pub fn receive(fd: i32, bytes: []u8, info: *Info, flags: u32) i64 {
    var storage: [256]u8 = undefined;
    var peer: p.SockAddrIn = undefined;
    const vector = [_]p.IoVec{p.IoVec.output(bytes)};
    var msg = p.MsgHdr.init(&vector);
    msg.msg_name = @intFromPtr(&peer);
    msg.msg_namelen = @sizeOf(p.SockAddrIn);
    msg.msg_control = @intFromPtr(&storage);
    msg.msg_controllen = storage.len;
    const n = api.recvmsg(fd, &msg, flags);
    if (n < 0) return n;
    info.* = .{ .flags = msg.msg_flags };
    if (msg.msg_namelen == @sizeOf(p.SockAddrIn)) info.peer = peer;
    if (msg.msg_controllen > storage.len) return p.negErrno(.EIO);
    info.decode(storage[0..msg.msg_controllen]) catch return p.negErrno(.EIO);
    return n;
}

/// Enable or revoke broadcast sends on an IPv4 datagram socket.
pub fn broadcast(fd: i32, enabled: bool) i64 {
    return setFlag(fd, p.SOL_SOCKET, p.SO_BROADCAST, enabled);
}

/// Allow UDP address sharing when all overlapping binds opt in.
pub fn reuseAddress(fd: i32, enabled: bool) i64 {
    return setFlag(fd, p.SOL_SOCKET, p.SO_REUSEADDR, enabled);
}

/// Disable this flag to receive only explicitly joined groups.
pub fn multicastAll(fd: i32, enabled: bool) i64 {
    return setFlag(fd, p.IPPROTO_IP, p.IP_MULTICAST_ALL, enabled);
}

/// Toggle delivery of this socket's multicast packets to local subscribers.
pub fn multicastLoop(fd: i32, enabled: bool) i64 {
    return setFlag(fd, p.IPPROTO_IP, p.IP_MULTICAST_LOOP, enabled);
}

fn setFlag(fd: i32, level: u32, option: u32, enabled: bool) i64 {
    const val: i32 = @intFromBool(enabled);
    return api.setsockopt(fd, level, option, mem.asBytes(&val));
}

/// Set the multicast hop limit independently of unicast IP_TTL.
pub fn multicastTtl(fd: i32, ttl: u8) i64 {
    return api.setsockopt(fd, p.IPPROTO_IP, p.IP_MULTICAST_TTL, mem.asBytes(&ttl));
}

/// Interface selectors use host byte order. Zero fields select the default.
pub const Interface = struct {
    index: i32 = 0,
    address: u32 = 0,

    fn request(self: Interface, group: u32) p.IpMreqn {
        return .{
            .imr_ifindex = self.index,
            .imr_address = mem.nativeToBig(u32, self.address),
            .imr_multiaddr = mem.nativeToBig(u32, group),
        };
    }
};

/// Select an outgoing multicast interface or restore automatic selection.
pub fn multicastInterface(fd: i32, interface: Interface) i64 {
    const req = interface.request(0);
    return api.setsockopt(fd, p.IPPROTO_IP, p.IP_MULTICAST_IF, mem.asBytes(&req));
}

/// Subscribe to a multicast group specified in host order.
pub fn join(fd: i32, group: u32, interface: Interface) i64 {
    const req = interface.request(group);
    return api.setsockopt(fd, p.IPPROTO_IP, p.IP_ADD_MEMBERSHIP, mem.asBytes(&req));
}

/// Release one membership across aliases of this file description.
pub fn leave(fd: i32, group: u32, interface: Interface) i64 {
    const req = interface.request(group);
    return api.setsockopt(fd, p.IPPROTO_IP, p.IP_DROP_MEMBERSHIP, mem.asBytes(&req));
}
