//! Layer 3 Ethernet, ARP and IPv4 ICMP for one /24 interface.
//! The owner serializes calls and supplies distinct input and output buffers.
//! No packet data survives a call. IP integers use the first octet as the MSB.

const std = @import("std");
const mem = std.mem;
const net = @import("../../drivers/net/device.zig");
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
    var sum: u32 = 0;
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
};

/// One pending echo probe, with a single expiring next-hop cache entry.
/// Incoming requests are answered independently of a local probe.
pub const Stack = struct {
    mac: Mac,
    address: u32,
    gateway: u32,
    neighbor: ?Neighbor = null,
    pending: ?Probe = null,
    sequence: u16 = 0,

    fn onLink(self: *const Stack, ip: u32) bool {
        return ip >> 8 == self.address >> 8;
    }

    fn unicast(self: *const Stack, ip: u32) bool {
        const first = ip >> 24;
        if (first == 0 or first == 127 or first >= 224 or ip == self.address) return false;
        return !self.onLink(ip) or (ip & 255 != 0 and ip & 255 != 255);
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
        self.ethernet(dst, 0x0800, out);
        const ip = out[14..34];
        @memset(ip, 0);
        ip[0] = 0x45;
        put16(ip[2..], @intCast(20 + len));
        put16(ip[6..], 0x4000); // Don't fragment.
        ip[8] = 64;
        ip[9] = 1;
        put32(ip[12..], self.address);
        put32(ip[16..], target);
        put16(ip[10..], checksum(ip));
    }

    fn echo(self: *Stack, dst: Mac, now: u64, out: *Frame) usize {
        self.pending.?.sent_us = now;
        self.ipHeader(dst, self.pending.?.target, 16, out);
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
        if (self.pending != null) return error.Busy;
        if (!self.unicast(target)) return error.InvalidAddress;
        const hop = if (self.onLink(target)) target else self.gateway;
        self.sequence +%= 1;
        self.pending = .{ .target = target, .hop = hop };
        if (self.neighbor) |peer| {
            if (peer.ip == hop and now -| peer.learned_us < cache_us) return self.echo(peer.mac, now, out);
        }
        return self.arp(hop, null, out);
    }

    /// Returns the completed round-trip time in microseconds, excluding ARP.
    pub fn result(self: *const Stack) ?u64 {
        return if (self.pending) |probe| probe.rtt_us else null;
    }

    /// Releases the probe slot, forgetting an unresponsive peer on timeout.
    pub fn finish(self: *Stack) void {
        if (self.result() == null) self.neighbor = null;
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
                if (!ours and !mem.eql(u8, data[0..6], &broadcast)) return 0;
                if (data.len < 42 or !mem.eql(u8, data[14..20], "\x00\x01\x08\x00\x06\x04")) return 0;
                if (!mem.eql(u8, data[22..28], &src) or get32(data[38..]) != self.address) return 0;
                const ip = get32(data[28..]);
                const op = get16(data[20..]);
                if (op == 1 and ip == 0) return self.arp(0, src, out);
                if (!self.onLink(ip) or !self.unicast(ip)) return 0;
                if (op == 1) return self.arp(ip, src, out);
                if (op != 2 or !ours or !mem.eql(u8, data[32..38], &self.mac)) return 0;
                const probe = self.pending orelse return 0;
                if (probe.sent_us != null or probe.hop != ip) return 0;
                self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                return self.echo(src, now, out);
            },
            0x0800 => if (ours) return self.icmpPacket(src, data[14..], now, out),
            else => {},
        }
        return 0;
    }

    fn icmpPacket(self: *Stack, src: Mac, ip: []const u8, now: u64, out: *Frame) usize {
        if (ip.len < 28 or ip[0] != 0x45 or ip[8] == 0 or ip[9] != 1) return 0;
        const total = get16(ip[2..]);
        // Exclude Ethernet padding, options, fragments and nonlocal traffic.
        if (total < 28 or total > ip.len or get16(ip[6..]) & 0xbfff != 0 or
            get32(ip[16..]) != self.address or checksum(ip[0..20]) != 0) return 0;
        const sender = get32(ip[12..]);
        if (!self.unicast(sender)) return 0;
        const icmp = ip[20..total];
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
        if (probe.rtt_us != null or sender != probe.target or get16(icmp[4..]) != echo_id or
            get16(icmp[6..]) != self.sequence or mem.readInt(u64, icmp[8..16], .big) != sent) return 0;
        self.pending.?.rtt_us = now -| sent;
        return 0;
    }
};

const testing = std.testing;
const client = Stack{ .mac = .{ 2, 0, 0, 0, 0, 1 }, .address = 0x0a00020f, .gateway = 0x0a000202 };
const router = Stack{ .mac = .{ 2, 0, 0, 0, 0, 2 }, .address = 0x0a000202, .gateway = 0x0a000202 };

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
