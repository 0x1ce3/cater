//! Independent host-side IPv6 Ethernet peer. One worker acts as the
//! router and a second on-link host with distinct MAC addresses. Frame
//! slices are borrowed only until receive returns, under one owner.
const std = @import("std");
const mem = std.mem;
const wire = @import("ethernet.zig");
const Frame = wire.Frame;
const transport = @import("ipv6_stream.zig");
const Ip = [16]u8;
const Mac = [6]u8;
const unspecified: Ip = @splat(0);
const router = words(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 1 });
const all_nodes = words(.{ 0xff02, 0, 0, 0, 0, 0, 0, 1 });
const all_routers = words(.{ 0xff02, 0, 0, 0, 0, 0, 0, 2 });
const group = words(.{ 0xff02, 0, 0, 0, 0, 0, 0, 0xca7e });
const link = words(.{ 0xfe80, 0, 0, 0, 0x5054, 0xff, 0xfeca, 0x7e15 });
const prefix = words(.{ 0x2001, 0xdb8, 0xca7e, 1, 0, 0, 0, 0 });
const guest = words(.{ 0x2001, 0xdb8, 0xca7e, 1, 0x5054, 0xff, 0xfeca, 0x7e15 });
const direct = words(.{ 0x2001, 0xdb8, 0xca7e, 1, 0, 0, 0, 0x123 });
const absent = words(.{ 0x2001, 0xdb8, 0xca7e, 1, 0, 0, 0, 0xdead });
const remote = words(.{ 0x2001, 0xdb8, 0xaa, 0, 0, 0, 0, 0x42 });
const peer_mac: Mac = .{ 2, 0, 0, 0, 0, 2 };
const alert = [_]u8{ 58, 0, 5, 2, 0, 0, 1, 0 };

fn words(values: [8]u16) Ip {
    var result: Ip = undefined;
    for (values, 0..) |value, i| put(result[2 * i ..], value);
    return result;
}

fn get(data: []const u8) u16 {
    return mem.readInt(u16, data[0..2], .big);
}

fn put(data: []u8, value: u16) void {
    mem.writeInt(u16, data[0..2], value, .big);
}

fn same(a: Ip, b: Ip) bool {
    return mem.eql(u8, &a, &b);
}

fn solicited(address: Ip) Ip {
    var dest = words(.{ 0xff02, 0, 0, 0, 0, 1, 0xff00, 0 });
    @memcpy(dest[13..], address[13..]);
    return dest;
}

fn mac(address: Ip) Mac {
    if (address[0] == 0xff) return .{ 0x33, 0x33, address[12], address[13], address[14], address[15] };
    if (same(address, direct)) return peer_mac;
    if (same(address, guest) or same(address, link)) return wire.guest_mac.*;
    return wire.server_mac.*;
}

fn checksum(ip: []const u8, protocol: u8, body: []const u8) u16 {
    return wire.finish(wire.sum(ip[8..40]) + @as(u32, @intCast(body.len)) + protocol + wire.sum(body));
}

fn header(out: *Frame, from: Ip, to: Ip, next: u8, hops: u8, size: usize) []u8 {
    const frame = wire.start(out, &mac(to), 0x86dd, 40 + size);
    frame[6..12].* = mac(from);
    const ip = frame[14..];
    ip[0] = 0x60;
    put(ip[4..], @intCast(size));
    ip[6] = next;
    ip[7] = hops;
    ip[8..24].* = from;
    ip[24..40].* = to;
    return frame;
}

fn control(out: *Frame, from: Ip, to: Ip, hops: u8, body: []const u8) []const u8 {
    const mld = body[0] == 130;
    const frame = header(out, from, to, if (mld) 0 else 58, hops, body.len + @as(usize, if (mld) 8 else 0));
    if (mld) frame[54..62].* = alert;
    const message = frame[frame.len - body.len ..];
    @memcpy(message, body);
    put(message[2..], 0);
    put(message[2..], checksum(frame[14..], 58, message));
    return frame;
}

fn udp(out: *Frame, from: Ip, to: Ip, port: u16, data: []const u8) []u8 {
    return udpFrom(out, from, to, 42124, port, data);
}

fn udpFrom(out: *Frame, from: Ip, to: Ip, source: u16, port: u16, data: []const u8) []u8 {
    const frame = header(out, from, to, 17, 47, 8 + data.len);
    put(frame[14..], 0x6180);
    const body = frame[54..];
    put(body, source);
    put(body[2..], port);
    put(body[4..], @intCast(body.len));
    @memcpy(body[8..], data);
    const sum = checksum(frame[14..], 17, body);
    put(body[6..], if (sum == 0) 0xffff else sum);
    return frame;
}

fn streamReply(out: *Frame, source: Ip, reply: transport.Reply) []const u8 {
    if (reply.datagram) return udpFrom(out, source, guest, reply.source, reply.target, reply.data);
    const frame = header(out, source, guest, 6, 44, reply.length());
    const body = frame[54..];
    reply.encode(body);
    put(body[16..], checksum(frame[14..], 6, body));
    if (reply.corrupt) body[16] ^= 1;
    return frame;
}

fn advertisement(out: *Frame) []const u8 {
    var body: [88]u8 = @splat(0);
    body[0] = 134;
    body[4] = 63;
    put(body[6..], 600);
    mem.writeInt(u32, body[12..16], 200, .big);
    body[16..18].* = .{ 1, 1 };
    @memcpy(body[18..24], wire.server_mac);
    body[24..26].* = .{ 5, 1 };
    mem.writeInt(u32, body[28..32], 1400, .big);
    body[32..36].* = .{ 3, 4, 64, 0xc0 };
    mem.writeInt(u32, body[36..40], 18000, .big);
    mem.writeInt(u32, body[40..44], 9000, .big);
    body[48..64].* = prefix;
    body[64..66].* = .{ 25, 3 };
    mem.writeInt(u32, body[68..72], 1200, .big);
    body[72..88].* = direct;
    return control(out, router, all_nodes, 255, &body);
}

const Packet = struct {
    src: Ip,
    dst: Ip,
    body: []const u8,
    proto: u8,
    hops: u8,
    traffic: u8,
    mld: bool,

    fn parse(frame: []const u8) !Packet {
        if (frame.len < 62 or frame.len > 1514 or get(frame[12..]) != 0x86dd or !mem.eql(u8, frame[6..12], wire.guest_mac))
            return error.BadFrame;
        const ip = frame[14..];
        const dst = ip[24..40].*;
        if (!mem.eql(u8, frame[0..6], &mac(dst))) return error.BadNextHop;
        if (ip[0] >> 4 != 6 or get(ip[4..]) != ip.len - 40) return error.BadHeader;
        const has_alert = ip[6] == 0;
        if (has_alert and (ip.len < 56 or !mem.eql(u8, ip[40..48], &alert))) return error.BadRouterAlert;
        const proto = if (has_alert) ip[40] else ip[6];
        const body = if (has_alert) ip[48..] else ip[40..];
        if (proto != 58 and proto != 17 and proto != 6) return error.BadProtocol;
        if (checksum(ip, proto, body) != 0) return error.BadChecksum;
        if (has_alert != (proto == 58 and (body[0] == 131 or body[0] == 132))) return error.UnexpectedOptions;
        return .{ .src = ip[8..24].*, .dst = dst, .body = body, .proto = proto, .hops = ip[7], .traffic = @truncate(get(ip) >> 4), .mld = has_alert };
    }
};

const Phase = enum { discovery, mtu, invalid, route, join, query, multicast, leave, done };

/// Validate the sequence independently of the guest transcript.
pub const Peer = struct {
    ipv4: @import("group_link.zig").Peer = .{},
    phase: Phase = .discovery,
    failed: bool = false,
    rounds: usize = 0,
    subscribed: bool = false,
    link_dad: bool = false,
    solicited_router: bool = false,
    global_dad: bool = false,
    resolved: bool = false,
    missing: usize = 0,
    echoes: u8 = 0,
    streams: transport.Services = .{},

    /// Run until cancelled after the last serial command.
    pub fn serve(self: *Peer, io: std.Io, socket: std.Io.net.Socket) void {
        wire.serve(io, socket, self);
    }

    fn discovery(self: *Peer, packet: Packet, out: *Frame) !?[]const u8 {
        const message = packet.body;
        if (packet.hops != 255 or message[1] != 0) return error.BadDiscovery;
        if (message[0] == 133) {
            if (!self.link_dad or !same(packet.src, link) or !same(packet.dst, all_routers) or message.len != 16 or
                get(message[8..]) != 0x0101 or !mem.eql(u8, message[10..16], wire.guest_mac)) return error.BadRouterSolicitation;
            self.solicited_router = true;
            return advertisement(out);
        }
        if (message[0] != 135 or message.len < 24) return error.BadSolicitation;
        const target = message[8..24].*;
        if (!same(packet.dst, solicited(target)) and !same(packet.dst, target)) return error.BadDestination;
        if (same(packet.src, unspecified)) {
            if (!self.subscribed or message.len != 24 or same(packet.dst, target)) return error.BadDad;
            if (same(target, link)) {
                self.link_dad = true;
            } else if (self.solicited_router and same(target, guest)) {
                self.global_dad = true;
            } else return error.UnexpectedAddress;
            return null;
        }
        if (!self.global_dad or message.len != 32 or get(message[24..]) != 0x0101 or
            !mem.eql(u8, message[26..32], wire.guest_mac)) return error.BadSourceOption;
        if (same(target, router)) {
            if (!same(packet.src, link)) return error.BadSource;
        } else {
            if (!same(packet.src, guest)) return error.BadSource;
            if (same(target, absent)) {
                self.missing += 1;
                return null;
            }
            if (!same(target, direct)) return error.UnexpectedNextHop;
            self.resolved = true;
            if (self.phase == .discovery) self.phase = .mtu;
        }
        var reply: [32]u8 = @splat(0);
        reply[0] = 136;
        reply[4] = if (same(target, router)) 0xe0 else 0x60;
        reply[8..24].* = target;
        reply[24..26].* = .{ 2, 1 };
        reply[26..32].* = mac(target);
        return control(out, target, packet.src, 255, &reply);
    }

    fn membership(self: *Peer, packet: Packet, out: *Frame) !?[]const u8 {
        const body = packet.body;
        if (packet.hops != 1 or body.len != 24 or body[1] != 0 or get(body[4..]) != 0) return error.BadMld;
        const address = body[8..24].*;
        if (same(address, solicited(link))) {
            if (body[0] != 131 or !same(packet.dst, address) or
                (!same(packet.src, unspecified) and !same(packet.src, link))) return error.BadNodeReport;
            self.subscribed = true;
            return null;
        }
        if (!same(address, group) or !same(packet.src, link)) return error.BadGroup;
        if (body[0] == 132) {
            if (!same(packet.dst, all_routers) or self.phase != .leave) return error.BadDone;
            self.rounds += 1;
            self.phase = if (self.rounds == 1) .mtu else .done;
            return udp(out, direct, guest, 42123, "done");
        }
        if (!same(packet.dst, group)) return error.BadReport;
        if (self.phase == .join) {
            self.phase = .query;
            var query: [24]u8 = @splat(0);
            query[0] = 130;
            put(query[4..], 100);
            if (self.rounds == 0) query[8..24].* = group;
            return control(out, router, if (self.rounds == 0) group else all_nodes, 1, &query);
        }
        if (self.phase == .query) {
            self.phase = .multicast;
            return udp(out, router, group, 42125, "incoming");
        }
        if (self.phase != .multicast and self.phase != .leave) return error.UnexpectedReport;
        return null;
    }

    fn datagram(self: *Peer, packet: Packet, out: *Frame) ![]const u8 {
        const body = packet.body;
        if (!self.resolved or get(body[4..]) != body.len or get(body[6..]) == 0) return error.BadUdp;
        const payload = body[8..];
        if (self.phase == .done) {
            if (!same(packet.src, guest) or packet.hops != 63) return error.BadSource;
            if (get(body[2..]) == 53 and same(packet.dst, direct))
                return udpFrom(out, direct, guest, 53, get(body), try self.streams.dns(payload));
            if (get(body[2..]) == 42405 and same(packet.dst, remote))
                return streamReply(out, remote, try self.streams.initiate(get(body), payload));
            return error.UnexpectedService;
        }
        if (self.phase == .multicast) {
            if (get(body) != 42126 or get(body[2..]) != 42125 or !same(packet.src, link) or !same(packet.dst, group) or
                packet.hops != 5 or packet.traffic != 0x1c or !mem.eql(u8, payload, "multicast")) return error.BadMulticast;
            self.phase = .leave;
            return udp(out, direct, guest, 42123, "ack");
        }
        if (get(body) != 42123 or get(body[2..]) != 42124 or !same(packet.src, guest) or
            packet.hops != 63 or packet.traffic != 0x2c) return error.BadUnicast;
        if (self.phase == .mtu) {
            if (!same(packet.dst, direct) or payload.len != 1352) return error.BadMtu;
            for (payload, 0..) |byte, i| if (byte != @as(u8, @truncate(7 + i * 31))) return error.BadPayload;
            self.phase = .invalid;
            return udp(out, direct, guest, 42123, "mtu");
        }
        if (!same(packet.dst, remote)) return error.BadRoute;
        if (self.phase == .invalid and mem.eql(u8, payload, "invalid")) {
            const reply = udp(out, remote, guest, 42123, "bad");
            put(reply[60..], 0);
            self.phase = .route;
            return reply;
        }
        if (self.phase != .route or !mem.eql(u8, payload, "route")) return error.BadOrder;
        self.phase = .join;
        return udp(out, remote, guest, 42123, "routed");
    }

    /// Check both address families on the same NIC.
    pub fn receive(self: *Peer, frame: []const u8, out: *Frame) !?[]const u8 {
        if (frame.len < 14) return error.BadFrame;
        if (get(frame[12..]) != 0x86dd) return self.ipv4.receive(frame, out);
        const packet = try Packet.parse(frame);
        if (packet.mld) return self.membership(packet, out);
        if (packet.proto == 17) return try self.datagram(packet, out);
        if (packet.proto == 6) {
            if (self.phase != .done or !same(packet.src, guest) or packet.hops != 63 or
                (!same(packet.dst, direct) and !same(packet.dst, remote))) return error.BadTcpRoute;
            const reply = try self.streams.receive(same(packet.dst, direct), packet.body) orelse return null;
            return streamReply(out, packet.dst, reply);
        }
        if (packet.body[0] != 128) return self.discovery(packet, out);
        if (packet.body.len != 16 or packet.hops != 63 or packet.body[1] != 0) return error.BadEcho;
        if (same(packet.dst, router) and same(packet.src, link)) {
            self.echoes |= 1;
        } else if (same(packet.dst, direct) and same(packet.src, guest)) {
            self.echoes |= 2;
        } else return error.BadEchoTarget;
        var reply = packet.body[0..16].*;
        reply[0] = 129;
        return control(out, packet.dst, packet.src, 44, &reply);
    }

    /// Do not accept a partially completed run, even after a clean poweroff.
    pub fn verify(self: *const Peer) !void {
        if (self.failed or self.ipv4.phase != .join or self.phase != .done or self.rounds != 2 or
            self.echoes != 3 or self.missing == 0 or self.missing % 3 != 0)
        {
            std.debug.print("[link] IPv6 stopped in {s} after {d} rounds, echoes={d}, unanswered probes={d}\n", .{ @tagName(self.phase), self.rounds, self.echoes, self.missing });
            return error.IncompleteIpv6Test;
        }
        try self.streams.verify();
    }
};

test "IPv6 peer rejects incorrect Ethernet routing, checksum and truncation" {
    const t = std.testing;
    var buf: Frame = undefined;
    const frame = udp(&buf, guest, remote, 42124, "route");
    const parsed = try Packet.parse(frame);
    try t.expect(same(parsed.src, guest) and same(parsed.dst, remote));
    for (0..frame.len) |n| {
        if (Packet.parse(frame[0..n])) |_| return error.TruncatedAccepted else |_| {}
    }
    frame[0..6].* = peer_mac;
    try t.expectError(error.BadNextHop, Packet.parse(frame));
    frame[0..6].* = wire.server_mac.*;
    frame[frame.len - 1] ^= 1;
    try t.expectError(error.BadChecksum, Packet.parse(frame));
}

test "IPv6 TCP fixture checks the pseudo-header in both directions" {
    const t = std.testing;
    var streams: transport.Services = .{};
    var request: Frame = undefined;
    var response: Frame = undefined;
    const syn: transport.Reply = .{ .source = 49159, .target = 42401, .seq = 91, .next = 0, .flags = 2, .mss = 1340 };
    const frame = header(&request, guest, remote, 6, 63, syn.length());
    syn.encode(frame[54..]);
    put(frame[70..], checksum(frame[14..], 6, frame[54..]));
    frame[37] ^= 1;
    try t.expectError(error.BadChecksum, Packet.parse(frame));
    frame[37] ^= 1;
    const packet = try Packet.parse(frame);
    try t.expectEqual(6, packet.proto);
    const broken = streamReply(&response, remote, (try streams.receive(false, packet.body)).?);
    try t.expect(checksum(broken[14..], 6, broken[54..]) != 0);
    const valid = streamReply(&response, remote, (try streams.receive(false, packet.body)).?);
    try t.expectEqual(0, checksum(valid[14..], 6, valid[54..]));
    try t.expectEqual(42401, get(valid[54..]));
    try t.expectEqual(49159, get(valid[56..]));
    try t.expectEqual(92, mem.readInt(u32, valid[62..66], .big));
}
