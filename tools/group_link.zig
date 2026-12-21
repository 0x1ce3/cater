//! Host-side DHCP and IGMPv2 peer for the isolated Ethernet acceptance test.
//! One worker mutates Peer until the runner cancels and joins it. The host
//! never sends broadcast or multicast packets on its physical interfaces.
const std = @import("std");
const mem = std.mem;
const wire = @import("ethernet.zig");
const Frame = wire.Frame;
const guest = 0xc000022a;
const server = 0xc0000201;
const group = 0xef010203;
const routers = 0xe0000002;
const limited = 0xffffffff;
const directed = 0xc00002ff;
const magic = "\x63\x82\x53\x63";

fn destination(address: u32) *const [6]u8 {
    return switch (address) {
        group => "\x01\x00\x5e\x01\x02\x03",
        routers => "\x01\x00\x5e\x00\x00\x02",
        limited, directed => wire.broadcast,
        else => wire.guest_mac,
    };
}

fn udpChecksum(ip: []const u8, payload: []const u8) u16 {
    return wire.finish(wire.sum(ip[12..20]) + 17 + @as(u32, @intCast(payload.len)) + wire.sum(payload));
}

fn header(out: *Frame, src: u32, dst: u32, ttl: u8, proto: u8, size: usize) []u8 {
    const len: usize = if (proto == 2) 24 else 20;
    const bytes = wire.start(out, destination(dst), 0x0800, len + size);
    const ip = bytes[14..][0..len];
    ip[0] = if (proto == 2) 0x46 else 0x45;
    mem.writeInt(u16, ip[2..4], @intCast(len + size), .big);
    ip[8] = ttl;
    ip[9] = proto;
    mem.writeInt(u32, ip[12..16], src, .big);
    mem.writeInt(u32, ip[16..20], dst, .big);
    if (proto == 2) @memcpy(ip[20..24], "\x94\x04\x00\x00");
    mem.writeInt(u16, ip[10..12], wire.finish(wire.sum(ip)), .big);
    return bytes;
}

fn udp(out: *Frame, src: u32, dst: u32, ttl: u8, from: u16, to: u16, payload: []const u8) []u8 {
    const bytes = header(out, src, dst, ttl, 17, 8 + payload.len);
    const body = bytes[34..][0 .. 8 + payload.len];
    mem.writeInt(u16, body[0..2], from, .big);
    mem.writeInt(u16, body[2..4], to, .big);
    mem.writeInt(u16, body[4..6], @intCast(body.len), .big);
    @memcpy(body[8..], payload);
    const check = udpChecksum(bytes[14..], body);
    mem.writeInt(u16, body[6..8], if (check == 0) 0xffff else check, .big);
    return bytes;
}

fn igmp(out: *Frame, src: u32, dst: u32, kind: u8) []u8 {
    const bytes = header(out, src, dst, 1, 2, 8);
    const msg = bytes[38..46];
    msg[0] = kind;
    msg[1] = if (kind == 0x11) 1 else 0;
    mem.writeInt(u32, msg[4..8], group, .big);
    mem.writeInt(u16, msg[2..4], wire.finish(wire.sum(msg)), .big);
    return bytes;
}

fn response(out: *Frame, dst: u32, payload: []const u8) []u8 {
    return udp(out, server, dst, 25, 43125, 43123, payload);
}

const Phase = enum { discover, request, join, query, broadcast, subnet, multicast, leave, done };

/// Test dialogue, repeated once per guest runtime on the same lease.
pub const Peer = struct {
    phase: Phase = .discover,
    xid: u32 = 0,
    rounds: u8 = 0,
    failed: bool = false,

    /// Serve until the guest exits and the runner cancels this task.
    pub fn serve(self: *Peer, io: std.Io, socket: std.Io.net.Socket) void {
        wire.serve(io, socket, self);
    }

    fn dhcp(self: *Peer, req: []const u8, out: *Frame) ![]const u8 {
        if (req.len != 300 or !mem.eql(u8, req[0..3], "\x01\x01\x06") or
            !mem.eql(u8, req[28..34], wire.guest_mac) or !mem.eql(u8, req[236..240], magic) or
            !mem.eql(u8, req[240..242], "\x35\x01")) return error.BadDhcp;
        const xid = mem.readInt(u32, req[4..8], .big);
        const discover = req[242] == 1;
        if (discover) {
            if (self.phase != .discover and self.phase != .request) return error.UnexpectedDiscover;
            self.xid = xid;
            self.phase = .request;
        } else {
            if (req[242] != 3 or xid != self.xid or (self.phase != .request and self.phase != .join) or
                !mem.eql(u8, req[243..255], "\x32\x04\xc0\x00\x02\x2a\x36\x04\xc0\x00\x02\x01"))
                return error.BadRequest;
            self.phase = .join;
        }
        var reply: [300]u8 = @splat(0);
        @memcpy(reply[0..3], "\x02\x01\x06");
        @memcpy(reply[4..8], req[4..8]);
        mem.writeInt(u32, reply[16..20], guest, .big);
        @memcpy(reply[28..34], wire.guest_mac);
        @memcpy(reply[236..240], magic);
        const options = "\x35\x01\x02\x36\x04\xc0\x00\x02\x01\x01\x04\xff\xff\xff\x00" ++
            "\x03\x04\xc0\x00\x02\x01\x33\x04\x00\x00\x0e\x10\xff";
        @memcpy(reply[240..][0..options.len], options);
        if (!discover) reply[242] = 5;
        return udp(out, server, limited, 25, 67, 68, &reply);
    }

    fn membership(self: *Peer, ip: []const u8, dst: u32, out: *Frame) !?[]const u8 {
        if (ip.len != 32 or ip[8] != 1 or mem.readInt(u32, ip[12..16], .big) != guest or
            !mem.eql(u8, ip[20..24], "\x94\x04\x00\x00") or wire.finish(wire.sum(ip[24..])) != 0 or
            ip[25] != 0 or mem.readInt(u32, ip[28..32], .big) != group) return error.BadIgmp;
        if (ip[24] == 0x16 and dst == group) {
            switch (self.phase) {
                .join => {
                    self.phase = .query;
                    return igmp(out, server, group, 0x11);
                },
                .query => {
                    self.phase = .broadcast;
                    return response(out, group, "joined");
                },
                // An unsolicited retransmit can race a query on a busy host.
                .broadcast, .subnet, .multicast, .leave => return null,
                else => return error.UnexpectedReport,
            }
        }
        if (ip[24] != 0x17 or dst != routers or self.phase != .leave) return error.BadLeave;
        self.rounds += 1;
        self.phase = if (self.rounds == 2) .done else .join;
        return response(out, limited, "left");
    }

    fn datagram(self: *Peer, ip: []const u8, dst: u32, out: *Frame) ![]const u8 {
        const body = ip[20..];
        if (body.len < 8 or mem.readInt(u16, body[4..6], .big) != body.len or
            mem.readInt(u16, body[6..8], .big) == 0 or udpChecksum(ip, body) != 0) return error.BadUdp;
        const from = mem.readInt(u16, body[0..2], .big);
        const to = mem.readInt(u16, body[2..4], .big);
        const src = mem.readInt(u32, ip[12..16], .big);
        const payload = body[8..];
        if (from == 68 and to == 67 and src == 0 and dst == limited) return self.dhcp(payload, out);
        if (from != 43124 or to != 43123 or src != guest) return error.BadEndpoint;
        switch (self.phase) {
            .broadcast => {
                if (dst != limited or ip[8] != 22 or !mem.eql(u8, payload, "limited")) return error.BadBroadcast;
                self.phase = .subnet;
                return response(out, dst, "limited-ack");
            },
            .subnet => {
                if (dst != directed or ip[8] != 22 or !mem.eql(u8, payload, "directed")) return error.BadSubnet;
                self.phase = .multicast;
                return response(out, dst, "directed-ack");
            },
            .multicast => {
                if (dst != group or ip[8] != 13 or !mem.eql(u8, payload, "group")) return error.BadMulticast;
                self.phase = .leave;
                return response(out, dst, "group-ack");
            },
            else => return error.UnexpectedDatagram,
        }
    }

    /// Reject incorrect destinations, options, lengths, TTLs and checksums
    /// even when the payload happens to match the next expected message.
    pub fn receive(self: *Peer, frame: []const u8, out: *Frame) !?[]const u8 {
        if (frame.len < 14 or frame.len > out.len) return error.BadFrame;
        if (mem.readInt(u16, frame[12..14], .big) != 0x0800) return null;
        if (frame.len < 34 or !mem.eql(u8, frame[6..12], wire.guest_mac)) return error.BadFrame;
        const ip = frame[14..];
        const len = mem.readInt(u16, ip[2..4], .big);
        const hlen: usize = if (ip[9] == 2) 24 else 20;
        if (len > ip.len or len < hlen or ip[0] != (0x40 | (hlen / 4)) or
            mem.readInt(u16, ip[6..8], .big) & 0xbfff != 0 or
            wire.finish(wire.sum(ip[0..hlen])) != 0) return error.BadIp;
        const dst = mem.readInt(u32, ip[16..20], .big);
        if (!mem.eql(u8, frame[0..6], destination(dst))) return error.BadMac;
        return switch (ip[9]) {
            2 => self.membership(ip[0..len], dst, out),
            17 => try self.datagram(ip[0..len], dst, out),
            else => error.UnexpectedProtocol,
        };
    }

    /// The runner checks this only after the worker has stopped.
    pub fn verify(self: *const Peer) !void {
        if (self.failed or self.phase != .done or self.rounds != 2) {
            std.debug.print("[link] stopped in {s} after {d} rounds\n", .{ @tagName(self.phase), self.rounds });
            return error.IncompleteGroupTest;
        }
    }
};

fn fromGuest(bytes: []u8) []u8 {
    @memcpy(bytes[6..12], wire.guest_mac);
    return bytes;
}

test "wire fixture validates DHCP offers, requested address and matching transaction" {
    const t = std.testing;
    var peer: Peer = .{};
    var input: Frame = undefined;
    var output: Frame = undefined;
    var req: [300]u8 = @splat(0);
    @memcpy(req[0..3], "\x01\x01\x06");
    req[7] = 42;
    @memcpy(req[28..34], wire.guest_mac);
    @memcpy(req[236..240], magic);
    @memcpy(req[240..243], "\x35\x01\x01");
    const offer = (try peer.receive(fromGuest(udp(&input, 0, limited, 64, 68, 67, &req)), &output)).?;
    try t.expectEqual(2, offer[42 + 242]);
    try t.expectEqual(guest, mem.readInt(u32, offer[58..62], .big));
    req[242] = 3;
    @memcpy(req[243..255], "\x32\x04\xc0\x00\x02\x2a\x36\x04\xc0\x00\x02\x01");
    req[7] = 18;
    try t.expectError(error.BadRequest, peer.dhcp(&req, &output));
    req[7] = 42;
    const ack = try peer.dhcp(&req, &output);
    try t.expectEqual(5, ack[42 + 242]);
    try t.expectEqual(.join, peer.phase);
}

test "wire fixture checks IGMP, broadcast order and corrupted frames" {
    const t = std.testing;
    var peer: Peer = .{ .phase = .join };
    var input: Frame = undefined;
    var output: Frame = undefined;
    const report = fromGuest(igmp(&input, guest, group, 0x16));
    for (0..46) |n| try t.expectError(if (n < 34) error.BadFrame else error.BadIp, peer.receive(report[0..n], &output));
    report[5] ^= 1;
    try t.expectError(error.BadMac, peer.receive(report, &output));
    report[5] ^= 1;
    report[38] ^= 1;
    try t.expectError(error.BadIgmp, peer.receive(report, &output));
    report[38] ^= 1;
    const query = (try peer.receive(report, &output)).?;
    try t.expectEqual(0x11, query[38]);
    _ = try peer.receive(report, &output);
    const early = fromGuest(udp(&input, guest, directed, 22, 43124, 43123, "directed"));
    try t.expectError(error.BadBroadcast, peer.receive(early, &output));
    const packet = fromGuest(udp(&input, guest, limited, 22, 43124, 43123, "limited"));
    packet[42] ^= 1;
    try t.expectError(error.BadUdp, peer.receive(packet, &output));
    packet[42] ^= 1;
    const reply = (try peer.receive(packet, &output)).?;
    try t.expectEqualStrings("limited-ack", reply[42..53]);
    try t.expectEqual(.subnet, peer.phase);
}
