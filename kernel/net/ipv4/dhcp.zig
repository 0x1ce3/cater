//! Layer 3 DHCPv4 client for a single Ethernet interface. The interface
//! mutex protects the state machine. All deadlines use monotonic microseconds.
//! Only complete, matching replies can replace an active lease.

const std = @import("std");
const mem = std.mem;
const Mac = @import("../../drivers/net/device.zig").Mac;
const second = 1_000_000;
const cookie = "\x63\x82\x53\x63";
const Phase = enum { init, selecting, requesting, bound, renewing, rebinding };

fn get(data: []const u8) u32 {
    return mem.readInt(u32, data[0..4], .big);
}

fn put(data: []u8, value: u32) void {
    mem.writeInt(u32, data[0..4], value, .big);
}

fn host(ip: u32) bool {
    const first = ip >> 24;
    return first != 0 and first != 127 and first < 224;
}

const Options = struct {
    kind: u8 = 0,
    server: u32 = 0,
    mask: u32 = 0,
    gateway: u32 = 0,
    dns: u32 = 0,
    seconds: u32 = 0,
    t1: u32 = 0,
    t2: u32 = 0,

    fn parse(bytes: []const u8) ?Options {
        var opt: Options = .{};
        var rest = bytes;
        while (rest.len > 0) {
            const code = rest[0];
            if (code == 255) return if (host(opt.server)) opt else null;
            if (code == 0) {
                rest = rest[1..];
                continue;
            }
            if (rest.len < 2 or rest[1] > rest.len - 2) return null;
            const value = rest[2..][0..rest[1]];
            rest = rest[2 + value.len ..];
            switch (code) {
                53 => {
                    if (value.len != 1 or opt.kind != 0) return null;
                    opt.kind = value[0];
                },
                3, 6 => {
                    if (value.len == 0 or value.len % 4 != 0 or !host(get(value))) return null;
                    if (code == 3) opt.gateway = get(value) else opt.dns = get(value);
                },
                1, 51, 54, 58, 59 => {
                    if (value.len != 4) return null;
                    const field = switch (code) {
                        1 => &opt.mask,
                        51 => &opt.seconds,
                        54 => &opt.server,
                        58 => &opt.t1,
                        59 => &opt.t2,
                        else => unreachable,
                    };
                    if (field.* != 0) return null;
                    field.* = get(value);
                },
                else => {},
            }
        }
        return null;
    }
};

const Lease = struct {
    address: u32,
    mask: u32,
    gateway: u32,
    dns: u32,
    server: u32,
    server_mac: Mac,
    renew: u64,
    rebind: u64,
    expires: u64,
};

/// DISCOVER and REQUEST use the same transaction ID until a new negotiation.
pub const Client = struct {
    phase: Phase = .init,
    xid: u32 = 0,
    offered: u32 = 0,
    server: u32 = 0,
    next: u64 = 0,
    attempts: u8 = 0,
    lease: ?Lease = null,

    fn start(self: *Client, now: u64) void {
        self.* = .{ .phase = .selecting, .xid = self.xid +% 1 +% @as(u32, @truncate(now)) };
    }

    /// Advances retries, renewal and expiry. A true result requests transmission.
    pub fn tick(self: *Client, now: u64) bool {
        if (self.lease) |lease| {
            if (now >= lease.expires) {
                self.start(now);
            } else if (now >= lease.rebind and self.phase != .rebinding) {
                self.phase = .rebinding;
                self.next = now;
            } else if (now >= lease.renew and self.phase == .bound) {
                self.phase = .renewing;
                self.xid +%= 1;
                self.next = now;
            } else if (self.phase == .bound) return false;
        }
        if (now < self.next) return false;
        if (self.phase == .init or (self.phase == .requesting and self.attempts >= 4)) self.start(now);
        self.next = now + (@as(u64, 4 * second) << @intCast(@min(self.attempts, 4)));
        self.attempts +|= 1;
        return true;
    }

    /// Formats the BOOTP request in the caller's UDP payload buffer.
    pub fn request(self: *const Client, mac: Mac, buf: *[300]u8) void {
        @memset(buf, 0);
        @memcpy(buf[0..3], "\x01\x01\x06");
        put(buf[4..], self.xid);
        if (self.lease) |lease| put(buf[12..], lease.address) else buf[10] = 0x80;
        @memcpy(buf[28..34], &mac);
        @memcpy(buf[236..240], cookie);
        @memcpy(buf[240..243], "\x35\x01\x01");
        if (self.phase != .selecting) buf[242] = 3;
        var pos: usize = 243;
        if (self.phase == .requesting) {
            @memcpy(buf[243..245], "\x32\x04");
            put(buf[245..], self.offered);
            @memcpy(buf[249..251], "\x36\x04");
            put(buf[251..], self.server);
            pos = 255;
        }
        @memcpy(buf[pos..][0..9], "\x37\x06\x01\x03\x06\x33\x3a\x3b\xff");
    }

    /// Accepts replies for our MAC, transaction, selected server and address.
    /// A valid OFFER immediately triggers the selecting client's REQUEST.
    pub fn receive(self: *Client, mac: Mac, src: Mac, data: []const u8, now: u64) bool {
        if (self.phase == .init or self.phase == .bound or data.len < 241 or
            !mem.eql(u8, data[0..3], "\x02\x01\x06") or get(data[4..]) != self.xid or
            !mem.eql(u8, data[28..34], &mac) or !mem.eql(u8, data[236..240], cookie)) return false;
        const opt = Options.parse(data[240..]) orelse return false;
        const address = get(data[16..]);
        if (self.phase == .selecting) {
            if (opt.kind != 2 or !host(address)) return false;
            self.offered = address;
            self.server = opt.server;
            self.phase = .requesting;
            self.attempts = 0;
            self.next = now;
            return self.tick(now);
        }
        if (self.phase != .rebinding and opt.server != self.server) return false;
        if (opt.kind == 6) {
            self.* = .{ .xid = self.xid, .next = now + second };
            return false;
        }
        if (opt.kind != 5 or address != self.offered or opt.seconds == 0) return false;
        const hosts = ~opt.mask;
        if (opt.mask == 0 or hosts < 3 or hosts & (hosts +% 1) != 0 or
            address & hosts == 0 or address & hosts == hosts) return false;
        if (opt.gateway != 0 and (opt.gateway == address or (opt.gateway ^ address) & opt.mask != 0 or
            opt.gateway & hosts == 0 or opt.gateway & hosts == hosts)) return false;
        const duration = @as(u64, opt.seconds) * second;
        const t1 = if (opt.t1 == 0) duration / 2 else @as(u64, opt.t1) * second;
        const t2 = if (opt.t2 == 0) duration * 7 / 8 else @as(u64, opt.t2) * second;
        if (t1 >= t2 or t2 >= duration) return false;
        self.lease = .{
            .address = address,
            .mask = opt.mask,
            .gateway = opt.gateway,
            .dns = opt.dns,
            .server = opt.server,
            .server_mac = src,
            .renew = now + t1,
            .rebind = now + t2,
            .expires = now + duration,
        };
        self.server = opt.server;
        self.phase = .bound;
        self.attempts = 0;
        return false;
    }
};

test "DHCP binds only matching replies, renews, rebinds and expires" {
    const t = std.testing;
    const mac: Mac = .{ 2, 0, 0, 0, 0, 1 };
    const peer: Mac = .{ 2, 0, 0, 0, 0, 2 };
    var c: Client = .{};
    var packet: [300]u8 = undefined;
    try t.expect(c.tick(0));
    const xid = c.xid;
    c.request(mac, &packet);
    try t.expectEqual(1, packet[242]);
    try t.expect(!c.tick(second));
    try t.expect(c.tick(4 * second));
    try t.expectEqual(xid, c.xid);
    const now = 5 * second;
    packet[0] = 2;
    put(packet[16..], 0x0a2a012a);
    const opts = "\x35\x01\x02\x36\x04\x0a\x2a\x00\x02\x01\x04\xff\xff\x00\x00" ++
        "\x03\x04\x0a\x2a\x00\x02\x06\x04\x0a\x2a\x00\x03\x33\x04\x00\x00\x00\x08\xff";
    @memcpy(packet[240..][0..opts.len], opts);
    for (0..240 + opts.len) |n| try t.expect(!c.receive(mac, peer, packet[0..n], now));
    for ([_]usize{ 0, 1, 2, 4, 28, 236, 242, 244 }) |idx| {
        packet[idx] ^= 1;
        try t.expect(!c.receive(mac, peer, &packet, now));
        packet[idx] ^= 1;
    }
    try t.expect(c.receive(mac, peer, &packet, now));
    try t.expect(c.lease == null);
    var request_buf: [300]u8 = undefined;
    c.request(mac, &request_buf);
    try t.expectEqual(3, request_buf[242]);
    try t.expectEqual(c.offered, get(request_buf[245..]));
    try t.expectEqual(c.server, get(request_buf[251..]));
    packet[242] = 5;
    for ([_]usize{ 16, 248, 251, 257, 272 }) |idx| {
        const saved = packet[idx];
        packet[idx] = if (idx == 272) 0 else saved ^ 1;
        _ = c.receive(mac, peer, &packet, now);
        try t.expect(c.lease == null);
        packet[idx] = saved;
    }
    _ = c.receive(mac, peer, &packet, now);
    const lease = c.lease.?;
    try t.expectEqual(0xffff0000, lease.mask);
    try t.expectEqual(0x0a2a0003, lease.dns);
    try t.expect(!c.tick(now + 3 * second));
    try t.expect(c.tick(now + 4 * second));
    try t.expectEqual(Phase.renewing, c.phase);
    c.request(mac, &request_buf);
    try t.expectEqual(lease.address, get(request_buf[12..]));
    try t.expectEqual(55, request_buf[243]);
    var renewed = c;
    put(packet[4..], c.xid);
    _ = renewed.receive(mac, peer, &packet, lease.renew);
    try t.expectEqual(Phase.bound, renewed.phase);
    try t.expect(renewed.lease.?.expires > lease.expires);
    try t.expect(c.tick(now + 7 * second));
    try t.expectEqual(Phase.rebinding, c.phase);
    var rejected = c;
    packet[242] = 6;
    _ = rejected.receive(mac, peer, &packet, lease.rebind);
    try t.expect(rejected.lease == null and rejected.phase == .init);
    try t.expect(c.tick(now + 8 * second));
    try t.expect(c.lease == null and c.phase == .selecting);
}
