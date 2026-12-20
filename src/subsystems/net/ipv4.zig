//! Layer 3 Ethernet, ARP, ICMP, DHCP, UDP and TCP for one IPv4 interface.
//! The owner serializes calls. Pending datagrams are copied into the stack.
//! IP integers use the first octet as the MSB.

const std = @import("std");
const mem = std.mem;
const net = @import("../../drivers/net/device.zig");
const dhcp = @import("dhcp.zig");
const tcp = @import("tcp.zig");
const udp = @import("udp.zig");
const max_payload = @import("../../abi/native.zig").udp_max_payload;
const Frame = net.Frame;
const Mac = net.Mac;
const broadcast: Mac = @splat(0xff);
const echo_id = 0xca7e;
const cache_us = 60_000_000;

fn get16(bytes: []const u8) u16 {
    return mem.readInt(u16, bytes[0..2], .big);
}

fn get32(bytes: []const u8) u32 {
    return mem.readInt(u32, bytes[0..4], .big);
}

fn put16(bytes: []u8, value: u16) void {
    mem.writeInt(u16, bytes[0..2], value, .big);
}

fn put32(bytes: []u8, value: u32) void {
    mem.writeInt(u32, bytes[0..4], value, .big);
}

fn checksum(data: []const u8) u16 {
    return checksumWith(data, 0);
}

fn udpChecksum(src: u32, dst: u32, datagram: []const u8) u16 {
    return transportChecksum(src, dst, 17, datagram);
}

fn transportChecksum(src: u32, dst: u32, proto: u8, packet: []const u8) u16 {
    const pseudo = (src >> 16) + (src & 0xffff) + (dst >> 16) + (dst & 0xffff) + proto + @as(u32, @intCast(packet.len));
    return checksumWith(packet, pseudo);
}

fn checksumWith(data: []const u8, initial: u32) u16 {
    var sum = initial;
    var pos: usize = 0;
    while (pos + 1 < data.len) : (pos += 2) sum += get16(data[pos..]);
    if (pos < data.len) sum += @as(u32, data[pos]) << 8;
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

const Neighbor = struct { ip: u32, mac: Mac, learned_us: u64 };
const Probe = struct {
    target: u32,
    hop: u32,
    sent_us: ?u64 = null,
    rtt_us: ?u64 = null,
    port: u16 = 0,
    local: u16 = 0,
    size: usize = 0,
    invalidated: bool = false,
    send_only: bool = false,
};

/// One ICMP or UDP exchange and one TCP client share next-hop resolution.
/// Incoming requests are answered independently of a local probe.
pub const Stack = struct {
    mac: Mac,
    address: u32 = 0,
    gateway: u32 = 0,
    mask: u32 = 0,
    client_state: dhcp.Client = .{},
    payload: [max_payload]u8 = undefined,
    neighbor: ?Neighbor = null,
    pending: ?Probe = null,
    ports: udp.Table = .{},
    sequence: u16 = 0,
    stream: ?*tcp.Client = null,
    tcp_hop: u32 = 0,
    tcp_mac: ?Mac = null,
    recent: [8]?tcp.TimeWait = @splat(null),
    recent_index: usize = 0,

    fn onLink(self: *const Stack, ip: u32) bool {
        return (ip ^ self.address) & self.mask == 0;
    }

    fn unicast(self: *const Stack, ip: u32) bool {
        const first = ip >> 24;
        if (first == 0 or first == 127 or first >= 224 or ip == self.address) return false;
        return !self.onLink(ip) or (ip & ~self.mask != 0 and ip & ~self.mask != ~self.mask);
    }

    fn ethernet(self: *const Stack, dst: Mac, kind: u16, out: *Frame) void {
        @memcpy(out[0..6], &dst);
        @memcpy(out[6..12], &self.mac);
        put16(out[12..], kind);
    }

    fn arp(self: *const Stack, ip: u32, reply_to: ?Mac, out: *Frame) usize {
        self.ethernet(reply_to orelse broadcast, 0x0806, out);
        put16(out[14..], 1);
        put16(out[16..], 0x0800);
        out[18] = 6;
        out[19] = 4;
        put16(out[20..], if (reply_to == null) 1 else 2);
        @memcpy(out[22..28], &self.mac);
        put32(out[28..], self.address);
        @memcpy(out[32..38], &(reply_to orelse @as(Mac, @splat(0))));
        put32(out[38..], ip);
        @memset(out[42..60], 0);
        return 60;
    }

    fn ipHeader(self: *const Stack, dst: Mac, target: u32, len: usize, out: *Frame) void {
        self.header(dst, self.address, target, 1, len, out);
    }

    fn header(self: *const Stack, dst: Mac, source: u32, target: u32, proto: u8, len: usize, out: *Frame) void {
        self.ethernet(dst, 0x0800, out);
        const ip = out[14..34];
        @memset(ip, 0);
        ip[0] = 0x45;
        put16(ip[2..], @intCast(20 + len));
        put16(ip[6..], 0x4000); // Don't fragment.
        ip[8] = 64;
        ip[9] = proto;
        put32(ip[12..], source);
        put32(ip[16..], target);
        put16(ip[10..], checksum(ip));
    }

    // The payload already occupies the frame starting at byte 42.
    fn udpFrame(self: *const Stack, dst: Mac, source: u32, target: u32, local: u16, port: u16, size: usize, out: *Frame) usize {
        self.header(dst, source, target, 17, 8 + size, out);
        const packet = out[34..][0 .. 8 + size];
        put16(packet, local);
        put16(packet[2..], port);
        put16(packet[4..], @intCast(packet.len));
        put16(packet[6..], 0);
        const sum = udpChecksum(source, target, packet);
        put16(packet[6..], if (sum == 0) 0xffff else sum);
        const end = 42 + size;
        if (end < 60) @memset(out[end..60], 0);
        return @max(60, end);
    }

    fn applyLease(self: *Stack) void {
        const lease = self.client_state.lease;
        const address = if (lease) |l| l.address else 0;
        const mask = if (lease) |l| l.mask else 0;
        const gateway = if (lease) |l| l.gateway else 0;
        if (address == self.address and mask == self.mask and gateway == self.gateway) return;
        self.address = address;
        self.gateway = gateway;
        self.mask = mask;
        self.neighbor = null;
        if (self.pending) |*probe| probe.invalidated = true;
        if (self.stream) |client_state| client_state.failed = error.WouldBlock;
        self.recent = @splat(null);
    }

    fn dhcpFrame(self: *const Stack, out: *Frame) usize {
        const state = &self.client_state;
        state.request(self.mac, out[42..342]);
        if (state.phase == .renewing) {
            return self.udpFrame(state.lease.?.server_mac, self.address, state.server, 68, 67, 300, out);
        }
        return self.udpFrame(broadcast, self.address, 0xffffffff, 68, 67, 300, out);
    }

    /// Advances DHCP retries and removes expired routes before discovery.
    pub fn tick(self: *Stack, now: u64, out: *Frame) usize {
        const send = self.client_state.tick(now);
        self.applyLease();
        return if (send) self.dhcpFrame(out) else 0;
    }

    fn sendProbe(self: *Stack, dst: Mac, now: u64, out: *Frame) usize {
        self.pending.?.sent_us = now;
        const probe = self.pending.?;
        if (probe.port != 0) {
            @memcpy(out[42..][0..probe.size], self.payload[0..probe.size]);
            return self.udpFrame(dst, self.address, probe.target, probe.local, probe.port, probe.size, out);
        }
        self.ipHeader(dst, probe.target, 16, out);
        const icmp = out[34..50];
        @memset(icmp, 0);
        icmp[0] = 8;
        put16(icmp[4..], echo_id);
        put16(icmp[6..], self.sequence);
        // Match the echoed timestamp too, including after sequence wrap.
        mem.writeInt(u64, icmp[8..16], now, .big);
        put16(icmp[2..], checksum(icmp));
        @memset(out[50..60], 0);
        return 60;
    }

    /// Starts one ping. The first frame requests ARP unless a fresh mapping exists.
    pub fn begin(self: *Stack, target: u32, now: u64, out: *Frame) error{ Busy, InvalidAddress }!usize {
        return self.beginProbe(target, 0, 0, "", now, out);
    }

    /// Sends one unfragmented datagram after resolving its next hop.
    pub fn beginUdp(self: *Stack, target: u32, port: u16, data: []const u8, now: u64, out: *Frame) error{ Busy, InvalidAddress, InvalidSize }!usize {
        if (port == 0 or data.len > max_payload) return error.InvalidSize;
        return self.beginProbe(target, port, 0, data, now, out);
    }

    /// Reports the native exchange port reserved for a matching reply.
    pub fn nativePort(self: *const Stack) u16 {
        const probe = self.pending orelse return 0;
        return if (probe.send_only or probe.port == 0) 0 else probe.local;
    }

    /// An ARP miss reserves the shared probe slot until transmission.
    pub const DatagramTx = union(enum) { packet: usize, arp: usize };

    /// A cached route needs no probe state. A native request can keep its
    /// payload and sequence number while this datagram goes out.
    pub fn beginDatagram(self: *Stack, local: udp.Address, peer: udp.Address, data: []const u8, now: u64, out: *Frame) !DatagramTx {
        if (local.ip != 0 and local.ip != self.address) return error.AddressNotAvailable;
        if (peer.port == 0 or local.port == 0) return error.InvalidAddress;
        if (data.len > max_payload) return error.MessageTooLarge;
        const hop = try self.route(peer.ip);
        if (self.cachedMac(hop, now)) |mac| {
            @memcpy(out[42..][0..data.len], data);
            return .{ .packet = self.udpFrame(mac, self.address, peer.ip, local.port, peer.port, data.len, out) };
        }
        return .{ .arp = try self.beginProbe(peer.ip, peer.port, local.port, data, now, out) };
    }

    fn cachedMac(self: *const Stack, hop: u32, now: u64) ?Mac {
        const peer = self.neighbor orelse return null;
        return if (peer.ip == hop and now -| peer.learned_us < cache_us) peer.mac else null;
    }

    fn beginProbe(self: *Stack, target: u32, port: u16, local: u16, data: []const u8, now: u64, out: *Frame) error{ Busy, InvalidAddress }!usize {
        if (self.pending != null or (self.stream != null and self.tcp_mac == null)) return error.Busy;
        const hop = try self.route(target);
        self.sequence +%= 1;
        self.pending = .{
            .target = target,
            .hop = hop,
            .port = port,
            .local = if (port != 0 and local == 0) self.ports.ephemeral(0) else local,
            .size = data.len,
            .send_only = local != 0,
        };
        @memcpy(self.payload[0..data.len], data);
        if (self.cachedMac(hop, now)) |mac| return self.sendProbe(mac, now, out);
        return self.arp(hop, null, out);
    }

    fn route(self: *const Stack, target: u32) error{InvalidAddress}!u32 {
        if (self.address == 0 or !self.unicast(target)) return error.InvalidAddress;
        const hop = if (self.onLink(target)) target else self.gateway;
        if (hop == 0) return error.InvalidAddress;
        return hop;
    }

    fn tcpFrame(self: *const Stack, mac: Mac, target: u32, size: usize, out: *Frame) usize {
        if (size == 0) return 0;
        self.header(mac, self.address, target, 6, size, out);
        const packet = out[34..][0..size];
        put16(packet[16..], transportChecksum(self.address, target, 6, packet));
        const end = 34 + size;
        if (end < 60) @memset(out[end..60], 0);
        return @max(60, end);
    }

    /// Wraps a TCP segment already written to the interface's transmit buffer.
    pub fn wrapTcp(self: *const Stack, size: usize, out: *Frame) usize {
        if (size == 0) return 0;
        return self.tcpFrame(self.tcp_mac.?, self.stream.?.target, size, out);
    }

    fn sendSyn(self: *Stack, mac: Mac, now: u64, out: *Frame) usize {
        self.tcp_mac = mac;
        const stream = self.stream.?;
        const iss = @as(u32, @truncate(now)) +% (@as(u32, stream.local) << 16);
        return self.wrapTcp(stream.open(iss, now, out[34..]), out);
    }

    /// Attaches caller-owned state until detachTcp. Only one ARP lookup may
    /// be in progress, but a connected stream does not occupy the UDP slot.
    pub fn beginTcp(self: *Stack, stream: *tcp.Client, now: u64, out: *Frame) error{ Busy, InvalidAddress }!usize {
        if (self.stream != null or (self.pending != null and self.pending.?.sent_us == null)) return error.Busy;
        if (stream.port == 0) return error.InvalidAddress;
        self.tcp_hop = try self.route(stream.target);
        // Fresh local ports keep late segments separate across successive opens.
        next_port: while (true) {
            self.sequence +%= 1;
            stream.local = 49152 + self.sequence % 16384;
            for (self.recent) |entry| {
                const old = entry orelse continue;
                if (old.local == stream.local and now < old.expires) continue :next_port;
            }
            break;
        }
        self.stream = stream;
        self.tcp_mac = null;
        if (self.cachedMac(self.tcp_hop, now)) |mac| return self.sendSyn(mac, now, out);
        stream.deadline = now + 1_000_000;
        return self.arp(self.tcp_hop, null, out);
    }

    /// Advances ARP and TCP retransmission deadlines independently of user I/O.
    pub fn tickTcp(self: *Stack, now: u64, out: *Frame) usize {
        const stream = self.stream orelse return 0;
        if (stream.failed != null) return 0;
        if (self.tcp_mac == null) {
            if (now < stream.deadline) return 0;
            if (stream.retries != 0) {
                stream.failed = error.TimedOut;
                return 0;
            }
            stream.retries = 1;
            stream.deadline = now + 1_000_000;
            return self.arp(self.tcp_hop, null, out);
        }
        return self.wrapTcp(stream.tick(now, out[34..]), out);
    }

    /// Keeps a bounded history of completed four-tuples for duplicate FINs.
    pub fn detachTcp(self: *Stack, now: u64) void {
        const stream = self.stream.?;
        if (stream.complete()) {
            self.recent[self.recent_index] = stream.timeWait(now);
            self.recent_index = (self.recent_index + 1) % self.recent.len;
        } else self.neighbor = null;
        self.stream = null;
        self.tcp_mac = null;
    }

    /// Returns the completed round-trip time in microseconds, excluding ARP.
    pub fn result(self: *const Stack) ?u64 {
        return if (self.pending) |probe| probe.rtt_us else null;
    }

    /// Releases the probe slot, forgetting an unresponsive peer on timeout.
    pub fn finish(self: *Stack) void {
        if (self.pending) |probe| {
            if (probe.rtt_us == null and !(probe.send_only and probe.sent_us != null)) self.neighbor = null;
        }
        self.pending = null;
    }

    /// Validates one frame. Returns the reply length, or zero for no transmission.
    pub fn receive(self: *Stack, data: []const u8, now: u64, out: *Frame) usize {
        if (data.len < 14 or data.len > out.len) return 0;
        const src = data[6..12].*;
        if (src[0] & 1 != 0 or mem.allEqual(u8, &src, 0) or mem.eql(u8, &src, &self.mac)) return 0;
        const ours = mem.eql(u8, data[0..6], &self.mac);
        switch (get16(data[12..])) {
            0x0806 => {
                if (self.address == 0 or (!ours and !mem.eql(u8, data[0..6], &broadcast))) return 0;
                if (data.len < 42 or !mem.eql(u8, data[14..20], "\x00\x01\x08\x00\x06\x04")) return 0;
                if (!mem.eql(u8, data[22..28], &src) or get32(data[38..]) != self.address) return 0;
                const ip = get32(data[28..]);
                const op = get16(data[20..]);
                if (op == 1 and ip == 0) return self.arp(0, src, out);
                if (!self.onLink(ip) or !self.unicast(ip)) return 0;
                if (op == 1) return self.arp(ip, src, out);
                if (op != 2 or !ours or !mem.eql(u8, data[32..38], &self.mac)) return 0;
                if (self.stream) |stream| {
                    if (self.tcp_mac == null and stream.failed == null and ip == self.tcp_hop) {
                        self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                        return self.sendSyn(src, now, out);
                    }
                }
                const probe = self.pending orelse return 0;
                if (probe.invalidated or probe.sent_us != null or probe.hop != ip) return 0;
                self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                return self.sendProbe(src, now, out);
            },
            0x0800 => if (ours or mem.eql(u8, data[0..6], &broadcast)) return self.ipPacket(src, ours, data[14..], now, out),
            else => {},
        }
        return 0;
    }

    fn ipPacket(self: *Stack, src: Mac, ours: bool, ip: []const u8, now: u64, out: *Frame) usize {
        if (ip.len < 28 or ip[0] != 0x45 or ip[8] == 0) return 0;
        const total = get16(ip[2..]);
        // Exclude Ethernet padding, options, fragments and nonlocal traffic.
        if (total < 28 or total > ip.len or get16(ip[6..]) & 0xbfff != 0 or
            checksum(ip[0..20]) != 0) return 0;
        const sender = get32(ip[12..]);
        const dest = get32(ip[16..]);
        if (!self.unicast(sender)) return 0;
        const local = ours and self.address != 0 and dest == self.address;
        const body = ip[20..total];
        if (local and ip[9] == 6) {
            if (body.len < 20 or transportChecksum(sender, dest, 6, body) != 0) return 0;
            if (self.stream) |stream| {
                if (self.tcp_mac != null and sender == stream.target and get16(body[2..]) == stream.local) {
                    return self.wrapTcp(stream.receive(body, now, out[34..]), out);
                }
            }
            for (&self.recent) |*entry| {
                if (entry.*) |*old| {
                    const size = old.reply(sender, body, now, out[34..]);
                    if (size != 0) return self.tcpFrame(src, sender, size, out);
                }
            }
            return 0;
        }
        if (ip[9] == 17) {
            if (get16(body[4..]) != body.len or (get16(body[6..]) != 0 and udpChecksum(sender, dest, body) != 0)) return 0;
            const port = get16(body);
            const to = get16(body[2..]);
            const bytes = body[8..];
            if (port == 67 and to == 68) {
                if (!local and dest != 0xffffffff and (bytes.len < 20 or dest != get32(bytes[16..]))) return 0;
                const send = self.client_state.receive(self.mac, src, bytes, now);
                self.applyLease();
                return if (send) self.dhcpFrame(out) else 0;
            }
            if (!local or to == 0 or bytes.len > max_payload) return 0;
            if (to != self.nativePort()) {
                self.ports.deliver(.{ .ip = dest, .port = to }, .{ .ip = sender, .port = port }, bytes);
                return 0;
            }
            const probe = self.pending.?;
            if (probe.invalidated or probe.sent_us == null or probe.rtt_us != null or
                port != probe.port or sender != probe.target) return 0;
            @memcpy(self.payload[0..bytes.len], bytes);
            self.pending.?.size = bytes.len;
            self.pending.?.rtt_us = now -| probe.sent_us.?;
            return 0;
        }
        if (!local or ip[9] != 1) return 0;
        const icmp = body;
        if (icmp[1] != 0 or checksum(icmp) != 0) return 0;
        if (icmp[0] == 8) {
            self.ipHeader(src, sender, icmp.len, out);
            const reply = out[34..][0..icmp.len];
            @memcpy(reply, icmp);
            reply[0] = 0;
            put16(reply[2..], 0);
            put16(reply[2..], checksum(reply));
            const len = 34 + icmp.len;
            if (len < 60) @memset(out[len..60], 0);
            return @max(60, len);
        }
        if (icmp[0] != 0 or icmp.len != 16) return 0;
        const probe = self.pending orelse return 0;
        const sent = probe.sent_us orelse return 0;
        if (probe.invalidated or probe.port != 0 or probe.rtt_us != null or sender != probe.target or get16(icmp[4..]) != echo_id or
            get16(icmp[6..]) != self.sequence or mem.readInt(u64, icmp[8..16], .big) != sent) return 0;
        self.pending.?.rtt_us = now -| sent;
        return 0;
    }
};

const testing = std.testing;
const client = Stack{ .mask = 0xffffff00, .mac = .{ 2, 0, 0, 0, 0, 1 }, .address = 0x0a00020f, .gateway = 0x0a000202 };
const router = Stack{ .mask = 0xffffff00, .mac = .{ 2, 0, 0, 0, 0, 2 }, .address = 0x0a000202, .gateway = 0x0a000202 };

test "ARP resolution, ICMP echo, correlation, route selection and cache lifetime" {
    var a = client;
    var b = router;
    var x: Frame = undefined;
    var y: Frame = undefined;
    try testing.expectEqual(60, try a.begin(b.address, 1, &x));
    try testing.expectError(error.Busy, a.begin(b.address, 2, &x));
    try testing.expectEqual(0x0806, get16(x[12..]));
    try testing.expectEqual(60, b.receive(x[0..60], 3, &y));
    try testing.expectEqual(2, get16(y[20..]));
    y[22] ^= 2;
    try testing.expectEqual(0, a.receive(y[0..60], 4, &x));
    y[22] ^= 2;
    try testing.expectEqual(60, a.receive(y[0..60], 5, &x));
    try testing.expectEqual(0x0800, get16(x[12..]));
    try testing.expectEqual(60, b.receive(x[0..60], 6, &y));
    try testing.expectEqual(0, y[34]);
    try testing.expectEqual(0, a.receive(y[0..60], 12, &x));
    try testing.expectEqual(7, a.result().?);
    a.finish();
    _ = try a.begin(b.address, 40, &x);
    try testing.expectEqual(0x0800, get16(x[12..]));
    _ = a.receive(y[0..60], 45, &x);
    try testing.expect(a.result() == null);
    _ = b.receive(x[0..60], 46, &y);
    _ = a.receive(y[0..60], 47, &x);
    try testing.expectEqual(7, a.result().?);
    a.finish();
    _ = try a.begin(0xc0000201, 100, &x);
    try testing.expectEqualSlices(u8, &b.mac, x[0..6]);
    try testing.expectEqual(0xc0000201, get32(x[30..]));
    a.finish();
    try testing.expect(a.neighbor == null);
    a.neighbor = .{ .ip = b.address, .mac = b.mac, .learned_us = 5 };
    _ = try a.begin(b.address, 5 + cache_us, &x);
    try testing.expectEqual(0x0806, get16(x[12..]));
}

test "ICMP checksum, odd payload and Ethernet padding" {
    try testing.expectEqual(0x220d, checksum("\x00\x01\xf2\x03\xf4\xf5\xf6\xf7"));
    var a = client;
    var b = router;
    var x: Frame = @splat(0);
    var y: Frame = @splat(0xaa);
    a.ipHeader(b.mac, b.address, 11, &x);
    x[34] = 8;
    @memcpy(x[42..45], "abc");
    put16(x[36..], checksum(x[34..45]));
    try testing.expectEqual(60, b.receive(x[0..60], 0, &y));
    try testing.expectEqual(0, checksum(y[34..45]));
    try testing.expectEqualStrings("abc", y[42..45]);
    try testing.expect(mem.allEqual(u8, y[45..60], 0));
    for (0..45) |len| try testing.expectEqual(0, b.receive(x[0..len], 0, &y));
    for ([_]usize{ 0, 6, 12, 14, 16, 22, 23, 24, 30, 34, 35, 36, 44 }) |offset| {
        x[offset] ^= 1;
        try testing.expectEqual(0, b.receive(x[0..60], 0, &y));
        x[offset] ^= 1;
    }
    for ([_]u16{ 0x2000, 1, 0x8000 }) |flags| {
        put16(x[20..], flags);
        put16(x[24..], 0);
        put16(x[24..], checksum(x[14..34]));
        try testing.expectEqual(0, b.receive(x[0..60], 0, &y));
    }
}

test "reject non-unicast and local targets before creating a probe" {
    var a = client;
    var x: Frame = undefined;
    for ([_]u32{ 0, 0x7f000001, 0xe0000001, 0xffffffff, 0x0a000200, 0x0a0002ff, a.address }) |ip| {
        try testing.expectError(error.InvalidAddress, a.begin(ip, 0, &x));
        try testing.expect(a.pending == null);
    }
}

test "UDP checks length, checksum and endpoints before completing an exchange" {
    var a = client;
    var b = router;
    var x: Frame = undefined;
    var y: Frame = undefined;
    try testing.expectError(error.InvalidSize, a.beginUdp(b.address, 0, "", 0, &x));
    try testing.expectError(error.InvalidSize, a.beginUdp(b.address, 53, &y, 0, &x));
    try testing.expectEqual(60, try a.beginUdp(b.address, 53, "odd", 0, &x));
    try testing.expectEqual(60, b.receive(x[0..60], 1, &y));
    try testing.expectEqual(60, a.receive(y[0..60], 2, &x));
    try testing.expectError(error.Busy, a.begin(b.address, 3, &x));
    try testing.expectEqualStrings("odd", x[42..45]);
    try testing.expectEqual(0, udpChecksum(a.address, b.address, x[34..45]));
    try testing.expect(get16(x[40..]) != 0);
    const local = get16(x[34..]);
    @memcpy(y[42..47], "reply");
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local, 5, &y);
    for (0..47) |n| _ = a.receive(y[0..n], 4, &x);
    for ([_]usize{ 38, 40, 42, 46 }) |idx| {
        y[idx] ^= 1;
        _ = a.receive(y[0..60], 4, &x);
        y[idx] ^= 1;
    }
    _ = b.udpFrame(a.mac, b.address, a.address, 54, local, 5, &y);
    _ = a.receive(y[0..60], 4, &x);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local + 1, 5, &y);
    _ = a.receive(y[0..60], 4, &x);
    _ = b.udpFrame(a.mac, b.address + 1, a.address, 53, local, 5, &y);
    _ = a.receive(y[0..60], 4, &x);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local, 5, &y);
    _ = a.receive(y[0..60], 5, &x);
    try testing.expectEqual(3, a.result().?);
    try testing.expectEqualStrings("reply", a.payload[0..a.pending.?.size]);
    a.finish();

    // A late reply cannot satisfy a later exchange to the same endpoint.
    const full: [max_payload]u8 = @splat(0xa5);
    try testing.expectEqual(x.len, try a.beginUdp(b.address, 53, &full, 6, &x));
    _ = a.receive(y[0..60], 7, &x);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, get16(x[34..]), 0, &y);
    put16(y[40..], 0); // IPv4 permits omission of the UDP checksum.
    _ = a.receive(y[0..60], 8, &x);
    try testing.expectEqual(0, a.pending.?.size);
    try testing.expectEqual(2, a.result().?);
}

test "DHCP invalidates stale routes without releasing another caller's slot" {
    var a = client;
    var x: Frame = undefined;
    a.neighbor = .{ .ip = a.gateway, .mac = router.mac, .learned_us = 0 };
    _ = try a.begin(a.gateway, 0, &x);
    try testing.expectEqual(342, a.tick(1, &x));
    try testing.expect(a.address == 0 and a.neighbor == null and a.pending.?.invalidated);
    try testing.expectEqual(0, get32(x[26..]));
    try testing.expectEqual(0xffffffff, get32(x[30..]));
    try testing.expectEqual(68, get16(x[34..]));
    try testing.expectEqual(67, get16(x[36..]));
    try testing.expectError(error.Busy, a.begin(router.address, 2, &x));
    a.finish();
    try testing.expectError(error.InvalidAddress, a.begin(router.address, 3, &x));
}

fn peerTcp(out: *Frame, src: *const Stack, dst: *const Stack, local: u16, seq: u32, next: u32, flags: u8, data: []const u8) usize {
    const packet = out[34..];
    @memset(packet[0..20], 0);
    put16(packet, 80);
    put16(packet[2..], local);
    put32(packet[4..], seq);
    put32(packet[8..], next);
    packet[12] = 0x50;
    packet[13] = flags;
    put16(packet[14..], 4096);
    @memcpy(packet[20..][0..data.len], data);
    return src.tcpFrame(dst.mac, dst.address, 20 + data.len, out);
}

test "TCP checks endpoints, retransmits after ARP and acknowledges duplicate FIN after detach" {
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var buffers: tcp.Buffers = undefined;
    var stream = tcp.Client{ .target = b.address, .port = 80, .local = 0, .buffers = &buffers };
    try testing.expectEqual(60, try a.beginTcp(&stream, 0, &tx));
    try testing.expectError(error.Busy, a.begin(b.address, 1, &tx));
    try testing.expectEqual(60, a.tickTcp(1_000_000, &tx));
    try testing.expectEqual(60, b.receive(tx[0..60], 1_000_001, &rx));
    try testing.expectEqual(60, a.receive(rx[0..60], 1_000_002, &tx));
    try testing.expectEqual(6, tx[23]);
    try testing.expectEqual(2, tx[47]);
    try testing.expectEqual(0, transportChecksum(a.address, b.address, 6, tx[34..58]));
    const initial = tx[0..60].*;
    try testing.expectEqual(60, a.tickTcp(2_000_002, &tx));
    try testing.expectEqualSlices(u8, &initial, tx[0..60]);

    const port = stream.local;
    _ = peerTcp(&rx, &b, &a, port + 1, 300, stream.snd, 0x12, "");
    _ = a.receive(rx[0..60], 2_000_003, &tx);
    _ = peerTcp(&rx, &b, &a, port, 300, stream.snd, 0x12, "");
    rx[50] ^= 1;
    _ = a.receive(rx[0..60], 2_000_004, &tx);
    try testing.expect(!stream.connected);
    rx[50] ^= 1;
    try testing.expectEqual(60, a.receive(rx[0..60], 2_000_005, &tx));
    try testing.expect(stream.connected);
    try testing.expectEqual(536, stream.writable());
    try testing.expectEqual(60, a.wrapTcp(stream.write("xyz", 2_000_006, tx[34..]), &tx));
    try testing.expectEqual(0, transportChecksum(a.address, b.address, 6, tx[34..57]));
    _ = peerTcp(&rx, &b, &a, port, 301, stream.snd, 0x10, "");
    _ = a.receive(rx[0..60], 2_000_007, &tx);
    try testing.expect(!stream.outstanding());
    _ = a.wrapTcp(stream.shutdown(2_000_008, tx[34..]), &tx);
    const len = peerTcp(&rx, &b, &a, port, 301, stream.snd, 0x11, "bye");
    try testing.expectEqual(60, a.receive(rx[0..len], 2_000_009, &tx));
    try testing.expect(stream.complete());
    try testing.expectEqualStrings("bye", buffers.recv[0..stream.buffered]);
    a.detachTcp(2_000_010);
    try testing.expectEqual(60, a.receive(rx[0..len], 2_000_011, &tx));
    try testing.expectEqual(305, get32(tx[42..]));
    try testing.expectEqual(0, a.receive(rx[0..len], 122_000_011, &tx));
}

test "TCP route changes and ARP timeout unblock the connecting caller" {
    var a = client;
    var tx: Frame = undefined;
    var buffers: tcp.Buffers = undefined;
    var stream = tcp.Client{ .target = 0xc0000212, .port = 80, .local = 0, .buffers = &buffers };
    _ = try a.beginTcp(&stream, 0, &tx);
    try testing.expectEqual(a.gateway, get32(tx[38..]));
    _ = a.tickTcp(1_000_000, &tx);
    _ = a.tickTcp(2_000_000, &tx);
    try testing.expectEqual(error.TimedOut, stream.failed.?);
    a.detachTcp(2_000_000);
    stream = .{ .target = 0xc0000212, .port = 80, .local = 0, .buffers = &buffers };
    _ = try a.beginTcp(&stream, 3_000_000, &tx);
    _ = a.tick(3_000_001, &tx);
    try testing.expectEqual(error.WouldBlock, stream.failed.?);
    try testing.expectEqual(0, a.tickTcp(5_000_000, &tx));
    a.detachTcp(5_000_001);
}

test "UDP socket ARP, checksum and receive routing coexist with native exchanges" {
    var a = client;
    var b = router;
    var x: Frame = undefined;
    var y: Frame = undefined;
    const peer: udp.Address = .{ .ip = b.address, .port = 53 };
    const ep = try a.ports.bind(testing.allocator, .{ .ip = 0, .port = 49152 }, a.address, 0);
    defer {
        ep.release();
        a.ports.reap(testing.allocator);
    }
    try testing.expectEqual(60, (try a.beginDatagram(ep.local, peer, "", 0, &x)).arp);
    try testing.expectEqual(0x0806, get16(x[12..]));
    _ = b.receive(x[0..60], 1, &y);
    try testing.expectEqual(60, a.receive(y[0..60], 2, &x));
    try testing.expectEqual(ep.local.port, get16(x[34..]));
    try testing.expectEqual(8, get16(x[38..]));
    try testing.expectEqual(0, udpChecksum(a.address, b.address, x[34..42]));
    @memcpy(y[42..45], "one");
    _ = b.udpFrame(a.mac, b.address, a.address, peer.port, ep.local.port, 3, &y);
    y[43] ^= 1;
    _ = a.receive(y[0..60], 3, &x);
    try testing.expect(ep.peek() == null);
    y[43] ^= 1;
    _ = a.receive(y[0..60], 4, &x);
    try testing.expectEqual(peer, ep.peek().?.source);
    a.finish();
    _ = try a.beginUdp(b.address, 53, "probe", 5, &x);
    try testing.expectEqual(0x0800, get16(x[12..]));
    try testing.expect(a.nativePort() != ep.local.port);
    try testing.expectEqual(60, (try a.beginDatagram(ep.local, peer, "two", 6, &x)).packet);
    try testing.expectEqual(ep.local.port, get16(x[34..]));
    try testing.expectEqualStrings("two", x[42..45]);
    try testing.expectEqualStrings("probe", a.payload[0..5]);
    _ = a.receive(y[0..60], 6, &x);
    try testing.expectEqual(2, ep.count);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, peer.port, a.nativePort(), 3, &y);
    _ = a.receive(y[0..60], 7, &x);
    try testing.expectEqual(2, a.result().?);
    try testing.expectEqual(2, ep.count);
    a.finish();
}
