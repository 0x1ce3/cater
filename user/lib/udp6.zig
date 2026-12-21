//! Userspace IPv6 UDP helpers. All addresses use network-order octets,
//! ports are converted by SockAddrIn6 and control buffers live for one call.
const std = @import("std");
const mem = std.mem;
const abi = @import("cater_abi");
const p = abi.posix;
const api = @import("posix.zig");

/// Optional controls apply to this message alone.
pub const SendOptions = struct {
    hops: ?u8 = null,
    traffic: ?u8 = null,
    source: ?p.In6PktInfo = null,
};

/// Send a complete datagram to a scoped address or the connected peer.
pub fn send(fd: i32, peer: ?*const p.SockAddrIn6, bytes: []const u8, options: SendOptions, flags: u32) i64 {
    var storage: [2 * p.cmsg.space(i32) + p.cmsg.space(p.In6PktInfo)]u8 = undefined;
    var writer = p.cmsg.Writer{ .bytes = &storage };
    if (options.hops) |count| {
        const value: i32 = count;
        writer.append(p.IPPROTO_IPV6, p.IPV6_HOPLIMIT, mem.asBytes(&value));
    }
    if (options.traffic) |class| {
        const value: i32 = class;
        writer.append(p.IPPROTO_IPV6, p.IPV6_TCLASS, mem.asBytes(&value));
    }
    if (options.source) |pkt| writer.append(p.IPPROTO_IPV6, p.IPV6_PKTINFO, mem.asBytes(&pkt));
    const vec = [_]p.IoVec{p.IoVec.input(bytes)};
    var msg = p.MsgHdr.init(&vec);
    if (peer) |name| {
        msg.msg_name = @intFromPtr(name);
        msg.msg_namelen = @sizeOf(p.SockAddrIn6);
    }
    msg.msg_control = @intFromPtr(&storage);
    msg.msg_controllen = writer.used;
    return api.sendmsg(fd, &msg, flags);
}

/// Enable origin, destination, interface, traffic and arrival records.
pub fn enableInfo(fd: i32) i64 {
    for ([_]u32{ p.IPV6_RECVPKTINFO, p.IPV6_RECVHOPLIMIT, p.IPV6_RECVTCLASS, p.IPV6_RECVORIGDSTADDR }) |name| {
        const rc = set(fd, name, 1);
        if (rc < 0) return rc;
    }
    for ([_]u32{ p.SO_TIMESTAMPNS, p.SO_RXQ_OVFL }) |name| {
        const enabled: i32 = 1;
        const rc = api.setsockopt(fd, p.SOL_SOCKET, name, mem.asBytes(&enabled));
        if (rc < 0) return rc;
    }
    return 0;
}

/// A snapshot of the per-datagram fields returned by recvmsg.
pub const Info = struct {
    peer: ?p.SockAddrIn6 = null,
    packet: ?p.In6PktInfo = null,
    destination: ?p.SockAddrIn6 = null,
    hops: ?i32 = null,
    traffic: ?i32 = null,
    timestamp: ?p.Timespec = null,
    overflows: u32 = 0,
    flags: u32 = 0,

    fn decode(self: *Info, storage: []const u8) !void {
        var reader = p.cmsg.Reader{ .remaining = storage };
        while (try reader.next()) |item| {
            switch (item.level) {
                p.IPPROTO_IPV6 => switch (item.kind) {
                    p.IPV6_PKTINFO => self.packet = try item.value(p.In6PktInfo),
                    p.IPV6_ORIGDSTADDR => self.destination = try item.value(p.SockAddrIn6),
                    p.IPV6_HOPLIMIT => self.hops = try item.value(i32),
                    p.IPV6_TCLASS => self.traffic = try item.value(i32),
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

/// Decode one packet including a possible zero-length payload.
pub fn receive(fd: i32, bytes: []u8, info: *Info, flags: u32) i64 {
    var storage: [256]u8 = undefined;
    var peer: p.SockAddrIn6 = undefined;
    const vec = [_]p.IoVec{p.IoVec.output(bytes)};
    var msg = p.MsgHdr.init(&vec);
    msg.msg_name = @intFromPtr(&peer);
    msg.msg_namelen = @sizeOf(p.SockAddrIn6);
    msg.msg_control = @intFromPtr(&storage);
    msg.msg_controllen = storage.len;
    const n = api.recvmsg(fd, &msg, flags);
    if (n < 0) return n;
    info.* = .{ .flags = msg.msg_flags };
    if (msg.msg_namelen == @sizeOf(p.SockAddrIn6)) info.peer = peer;
    if (msg.msg_controllen > storage.len) return p.negErrno(.EIO);
    info.decode(storage[0..msg.msg_controllen]) catch return p.negErrno(.EIO);
    return n;
}

fn set(fd: i32, name: u32, value: i32) i64 {
    return api.setsockopt(fd, p.IPPROTO_IPV6, name, mem.asBytes(&value));
}

/// Select the default multicast egress link by index.
pub fn multicastInterface(fd: i32, index: u32) i64 {
    return set(fd, p.IPV6_MULTICAST_IF, @bitCast(index));
}

/// Set a hop limit for multicast separately from unicast.
pub fn multicastHops(fd: i32, hops: u8) i64 {
    return set(fd, p.IPV6_MULTICAST_HOPS, hops);
}

/// Enable or disable local copies of outgoing multicast.
pub fn multicastLoop(fd: i32, enabled: bool) i64 {
    return set(fd, p.IPV6_MULTICAST_LOOP, @intFromBool(enabled));
}

/// Accept host-wide or only socket-specific memberships.
pub fn multicastAll(fd: i32, enabled: bool) i64 {
    return set(fd, p.IPV6_MULTICAST_ALL, @intFromBool(enabled));
}

/// Subscribe on a specific interface, or zero for the default.
pub fn join(fd: i32, group: abi.ipv6.Address, index: u32) i64 {
    const req = p.Ipv6Mreq{ .ipv6mr_multiaddr = group, .ipv6mr_interface = index };
    return api.setsockopt(fd, p.IPPROTO_IPV6, p.IPV6_JOIN_GROUP, mem.asBytes(&req));
}

/// Leave an existing membership on the same interface.
pub fn leave(fd: i32, group: abi.ipv6.Address, index: u32) i64 {
    const req = p.Ipv6Mreq{ .ipv6mr_multiaddr = group, .ipv6mr_interface = index };
    return api.setsockopt(fd, p.IPPROTO_IPV6, p.IPV6_LEAVE_GROUP, mem.asBytes(&req));
}
