//! Host-only TCP and DNS peer for the private IPv6 link. A single packet
//! loop owns the state. Replies borrow the request or the peer's buffers
//! only until the enclosing Ethernet frame is encoded.
const std = @import("std");
const mem = std.mem;
const fin: u8 = 1;
const syn: u8 = 2;
const rst: u8 = 4;
const push: u8 = 8;
const ack: u8 = 16;
const mtu_mss = 1340;

fn get(bytes: []const u8) u16 {
    return mem.readInt(u16, bytes[0..2], .big);
}

fn put(bytes: []u8, value: u16) void {
    mem.writeInt(u16, bytes[0..2], value, .big);
}

const Segment = struct {
    source: u16,
    target: u16,
    seq: u32,
    next: u32,
    flags: u8,
    data: []const u8,

    fn parse(bytes: []const u8) !Segment {
        if (bytes.len < 20 or bytes.len > 20 + mtu_mss) return error.BadLength;
        const head = @as(usize, bytes[12] >> 4) * 4;
        if (head < 20 or head > bytes.len or get(bytes) == 0 or get(bytes[2..]) == 0) return error.BadSegment;
        // The advertised MTU is 1400 on this link, including the IP header.
        if (bytes[13] & syn != 0) {
            if (head != 24 or head != bytes.len or get(bytes[20..]) != 0x0204 or get(bytes[22..]) != mtu_mss)
                return error.BadMss;
        } else if (head != 20) return error.UnexpectedOption;
        return .{
            .source = get(bytes),
            .target = get(bytes[2..]),
            .seq = mem.readInt(u32, bytes[4..8], .big),
            .next = mem.readInt(u32, bytes[8..12], .big),
            .flags = bytes[13],
            .data = bytes[head..],
        };
    }
};

/// A reply before the caller fills in the IPv6 pseudo-header checksum.
pub const Reply = struct {
    source: u16,
    target: u16,
    seq: u32,
    next: u32,
    flags: u8,
    data: []const u8 = "",
    mss: u16 = 0,
    corrupt: bool = false,
    datagram: bool = false,

    /// Reserve exactly one option for a peer advertising its MSS.
    pub fn length(self: Reply) usize {
        return self.data.len + @as(usize, if (self.mss == 0) 20 else 24);
    }

    /// Write the segment with clear reserved fields and checksum.
    pub fn encode(self: Reply, bytes: []u8) void {
        const head: usize = if (self.mss != 0) 24 else 20;
        @memset(bytes[0..head], 0);
        put(bytes, self.source);
        put(bytes[2..], self.target);
        mem.writeInt(u32, bytes[4..8], self.seq, .big);
        mem.writeInt(u32, bytes[8..12], self.next, .big);
        bytes[12] = @intCast(head * 4);
        bytes[13] = self.flags;
        put(bytes[14..], 16384);
        if (self.mss != 0) {
            put(bytes[20..], 0x0204);
            put(bytes[22..], self.mss);
        }
        @memcpy(bytes[head..][0..self.data.len], self.data);
    }
};

const query = "\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x02v6\x04test\x00\x00";
const resolved = "\x20\x01\x0d\xb8\x00\xaa\x00\x00\x00\x00\x00\x00\x00\x00\x00\x42";
const suffix = "\xc0\x0c\x00\x1c\x00\x01\x00\x00\x00\x3c\x00\x10" ++ resolved;
const suffix4 = "\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x3c\x00\x04\xc0\x00\x02\x11";
const request_len = 2 + query.len + 3;

const Dns = struct {
    bytes: [2 + request_len + suffix.len]u8 = undefined,
    pending: ?[request_len]u8 = null,
    a: usize = 0,
    aaaa: usize = 0,

    fn udp(self: *Dns, message: []const u8) ![]const u8 {
        if (message.len != request_len or !mem.eql(u8, message[2..][0..query.len], query) or
            get(message[request_len - 2 ..]) != 1 or self.pending != null) return error.BadDnsQuestion;
        const out = self.bytes[2..];
        @memcpy(out[0..message.len], message);
        put(out[2..], 0x8180);
        switch (message[request_len - 3]) {
            1 => {
                self.a += 1;
                put(out[6..], 1);
                @memcpy(out[message.len..][0..suffix4.len], suffix4);
                return out[0 .. message.len + suffix4.len];
            },
            28 => {
                self.pending = message[0..request_len].*;
                out[2] |= 2;
                return out[0..message.len];
            },
            else => return error.BadRecordType,
        }
    }

    fn tcp(self: *Dns, bytes: []const u8) ![]const u8 {
        const original = self.pending orelse return error.UnexpectedDnsRetry;
        if (bytes.len != original.len + 2 or get(bytes) != original.len or !mem.eql(u8, bytes[2..], &original))
            return error.BadDnsRetry;
        self.pending = null;
        self.aaaa += 1;
        put(&self.bytes, self.bytes.len - 2);
        @memcpy(self.bytes[2..][0..original.len], &original);
        put(self.bytes[4..], 0x8180);
        put(self.bytes[8..], 1);
        @memcpy(self.bytes[2 + original.len ..], suffix);
        return &self.bytes;
    }
};

const Connection = struct {
    local: u16 = 0,
    remote: u16 = 0,
    seq: u32 = 0xffff_ff00,
    next: u32 = 0,
    received: usize = 0,
    sent_fin: bool = false,

    fn emit(self: *Connection, flags: u8, data: []const u8) Reply {
        const reply: Reply = .{
            .source = self.local,
            .target = self.remote,
            .seq = self.seq,
            .next = self.next,
            .flags = flags,
            .data = data,
        };
        self.seq +%= @intCast(data.len + @as(usize, @intFromBool(flags & (syn | fin) != 0)));
        if (flags & fin != 0) self.sent_fin = true;
        return reply;
    }

    fn accept(self: *Connection, s: Segment) !void {
        if (s.target != self.local or s.source != self.remote or s.seq != self.next or
            s.flags & ~(ack | push | fin) != 0 or s.flags & ack == 0 or @as(i32, @bitCast(s.next -% self.seq)) > 0)
            return error.BadStreamTuple;
        self.next +%= @intCast(s.data.len + @as(usize, @intFromBool(s.flags & fin != 0)));
        self.received += s.data.len;
    }
};

const http_name = "GET /check HTTP/1.0\r\nHost: v6.test:8080\r\nConnection: close\r\n\r\n";
const http_literal = "GET /check HTTP/1.0\r\nHost: [2001:db8:aa::42]:8080\r\nConnection: close\r\n\r\n";
const http_reply = "HTTP/1.0 200 OK\r\nContent-Length: 12\r\n\r\nIPv6 web OK\n";

/// One direct DNS server and one remote HTTP and echo peer. The scripts
/// serialize the opens but a preceding FIN may still be in flight.
pub const Services = struct {
    resolver: Dns = .{},
    dns_conn: Connection = .{},
    http: Connection = .{},
    active: Connection = .{},
    passive: Connection = .{},
    failed_syn: ?[2]u32 = null,
    http_named: bool = false,
    http_numeric: bool = false,
    echoed: usize = 0,
    completed: usize = 0,
    inbound: usize = 0,
    refused: usize = 0,
    trigger: u16 = 0,
    full_segment: bool = false,

    /// A UDP AAAA response requests a retry on the same address and port.
    pub fn dns(self: *Services, data: []const u8) ![]const u8 {
        return self.resolver.udp(data);
    }

    /// UDP provides a synchronization point after the guest calls listen.
    pub fn initiate(self: *Services, from: u16, data: []const u8) !Reply {
        if (from == 0) return error.BadControl;
        if (mem.eql(u8, data, "listen")) {
            if (self.trigger != 0) return error.BadOrder;
            self.trigger = from;
            self.passive = .{ .local = 42403, .remote = 42402 };
            var reply = self.passive.emit(syn, "");
            reply.mss = 997;
            return reply;
        }
        if (self.trigger != from or !mem.eql(u8, data, "closed")) return error.BadControl;
        return .{ .source = 42404, .target = 42406, .seq = 12345, .next = 0, .flags = syn, .mss = 997 };
    }

    fn callback(self: *Services, s: Segment) !Reply {
        if (s.target == 42404) {
            if (self.trigger == 0 or s.source != 42406 or s.flags != rst | ack or s.seq != 0 or
                s.next != 12346 or s.data.len != 0) return error.BadRefusal;
            const port = self.trigger;
            self.trigger = 0;
            self.refused += 1;
            return .{ .source = 42405, .target = port, .seq = 0, .next = 0, .flags = 0, .datagram = true, .data = "refused" };
        }
        const c = &self.passive;
        if (s.flags == syn | ack) {
            if (s.next != c.seq or s.source != c.remote) return error.BadSynAck;
            c.next = s.seq +% 1;
            return c.emit(ack | push | fin, "in\x00bound!");
        }
        try c.accept(s);
        if (s.next != c.seq) return error.BadInboundAck;
        const expected = "back\x00link";
        if (c.received > expected.len or !mem.eql(u8, expected[c.received - s.data.len .. c.received], s.data))
            return error.BadInboundReply;
        if (s.flags & fin != 0) {
            if (c.received != expected.len) return error.ShortInboundReply;
            self.inbound += 1;
        }
        return c.emit(ack, "");
    }

    fn start(self: *Services, c: *Connection, s: Segment) !Reply {
        c.* = .{ .local = s.target, .remote = s.source, .next = s.seq +% 1 };
        var reply = c.emit(syn | ack, "");
        if (s.target == 42401) {
            // The first SYN-ACK has an invalid checksum. A correct receiver
            // retransmits the same SYN before exposing a connected socket.
            if (self.failed_syn) |old| {
                if (old[0] != s.source or old[1] != s.seq) return error.WrongSynRetry;
                self.failed_syn = null;
                self.full_segment = false;
            } else {
                self.failed_syn = .{ s.source, s.seq };
                reply.corrupt = true;
            }
            // Exercise both the IPv6 default and an explicit smaller MSS.
            reply.mss = if (self.echoed == 0) 0 else 701;
        } else reply.mss = 1340;
        return reply;
    }

    fn web(self: *Services, request: []const u8) ![]const u8 {
        if (mem.eql(u8, request, http_name)) {
            self.http_named = true;
        } else if (mem.eql(u8, request, http_literal)) {
            self.http_numeric = true;
        } else return error.BadHttpRequest;
        return http_reply;
    }

    /// Require an on-link resolver and routed transport for all other traffic.
    pub fn receive(self: *Services, direct: bool, bytes: []const u8) !?Reply {
        const s = try Segment.parse(bytes);
        if (direct != (s.target == 53)) return error.BadTcpRoute;
        const c = switch (s.target) {
            53 => &self.dns_conn,
            8080 => &self.http,
            42401 => &self.active,
            42403, 42404 => {
                const reply = try self.callback(s);
                if (s.flags == ack and s.data.len == 0) return null;
                return reply;
            },
            else => return error.BadTcpPort,
        };
        if (s.flags == syn) return try self.start(c, s);
        if (self.failed_syn != null and s.target == 42401) return error.AcceptedCorruptSyn;
        try c.accept(s);
        if (s.flags & fin != 0) {
            if (s.data.len != 0 or s.next != c.seq) return error.BadFinalAck;
            if (s.target == 42401) {
                if (c.received != 4333 or !self.full_segment) return error.ShortEcho;
                self.echoed += 1;
                return c.emit(ack | fin, "");
            }
            if (!c.sent_fin) return error.MissingResponse;
            self.completed += 1;
            return c.emit(ack, "");
        }
        if (s.data.len == 0) return null;
        if (c.sent_fin) return error.DataAfterClose;
        if (s.target == 42401) {
            const limit: usize = if (self.echoed == 0) 1220 else 701;
            if (s.data.len > limit) return error.MssExceeded;
            if (s.data.len == limit) self.full_segment = true;
            for (s.data, c.received - s.data.len..) |byte, i|
                if (byte != @as(u8, @truncate(31 * i + 3))) return error.BadEchoPayload;
            return c.emit(ack | push, s.data);
        }
        const data = if (s.target == 53) try self.resolver.tcp(s.data) else try self.web(s.data);
        return c.emit(ack | push | fin, data);
    }

    /// Account for every handshake, retry and final close in the script.
    pub fn verify(self: *const Services) !void {
        if (self.resolver.a != 1 or self.resolver.aaaa != 2 or self.resolver.pending != null or
            !self.http_named or !self.http_numeric or self.completed != 4 or self.echoed != 2 or
            self.inbound != 2 or self.refused != 2 or self.trigger != 0 or self.failed_syn != null)
        {
            std.debug.print("[link] A={d} AAAA={d} HTTP={any}/{any} closed={d} echo={d} inbound={d} refused={d}\n", .{
                self.resolver.a, self.resolver.aaaa, self.http_named, self.http_numeric, self.completed, self.echoed, self.inbound, self.refused,
            });
            return error.IncompleteStreams;
        }
    }
};

test "wire peer validates the SYN MSS and rejects data after a bad handshake" {
    const t = std.testing;
    var services: Services = .{};
    var buf: [24]u8 = undefined;
    var client: Reply = .{ .source = 49153, .target = 42401, .seq = 0xffff_ffff, .next = 0, .flags = syn, .mss = 1340 };
    client.encode(&buf);
    for (0..buf.len) |n| {
        if (Segment.parse(buf[0..n])) |_| return error.ShortSynAccepted else |_| {}
    }
    try t.expectError(error.BadTcpRoute, services.receive(true, &buf));
    buf[23] ^= 1;
    try t.expectError(error.BadMss, services.receive(false, &buf));
    buf[23] ^= 1;
    const first = (try services.receive(false, &buf)).?;
    try t.expect(first.corrupt and first.next == 0);
    client.mss = 0;
    client.flags = ack;
    client.encode(buf[0..20]);
    try t.expectError(error.AcceptedCorruptSyn, services.receive(false, buf[0..20]));
    client.flags = syn;
    client.mss = 1340;
    client.encode(&buf);
    const again = (try services.receive(false, &buf)).?;
    try t.expect(!again.corrupt and again.seq == first.seq and again.mss == 0);
}

test "wire peer requires the original DNS ID and question over TCP" {
    const t = std.testing;
    var server: Dns = .{};
    const question = "\x02\x03" ++ query ++ "\x1c\x00\x01";
    try t.expectEqual(0x8380, get((try server.udp(question))[2..]));
    var retry: [2 + request_len]u8 = undefined;
    put(&retry, request_len);
    @memcpy(retry[2..], question);
    retry[2] ^= 1;
    try t.expectError(error.BadDnsRetry, server.tcp(&retry));
    retry[2] ^= 1;
    const response = try server.tcp(&retry);
    try t.expectEqual(response.len - 2, get(response));
    try t.expect(mem.endsWith(u8, response, resolved));
    try t.expectError(error.UnexpectedDnsRetry, server.tcp(&retry));
}
