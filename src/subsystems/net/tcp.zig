//! Layer 3 TCP handshakes and ordered byte streams. The interface mutex
//! serializes all transitions. IPv4 validates the pseudo-header checksum.
//! A single outstanding segment bounds memory and keeps retransmits exact.

const std = @import("std");
const mem = std.mem;
const fin = 0x01;
const syn = 0x02;
const rst = 0x04;
const psh = 0x08;
const ack = 0x10;
const initial_rto = 1_000_000;
const max_segment = 1460;
const receive_window = 4096;

/// Storage belongs to the connection for its entire lifetime.
pub const Buffers = struct {
    send: [max_segment]u8 = undefined,
    recv: [receive_window]u8 = undefined,
};

/// Terminal transport errors survive until the caller releases its handle.
pub const Failure = error{ ConnectionRefused, ConnectionReset, TimedOut, WouldBlock };

fn get16(data: []const u8) u16 {
    return mem.readInt(u16, data[0..2], .big);
}

fn get32(data: []const u8) u32 {
    return mem.readInt(u32, data[0..4], .big);
}

fn put16(data: []u8, value: u16) void {
    mem.writeInt(u16, data[0..2], value, .big);
}

fn put32(data: []u8, value: u32) void {
    mem.writeInt(u32, data[0..4], value, .big);
}

fn before(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) < 0;
}

const Segment = struct {
    seq: u32,
    next: u32,
    flags: u8,
    window: u16,
    mss: u16 = 536,
    data: []const u8,

    fn parse(packet: []const u8, port: u16, local: u16) ?Segment {
        if (packet.len < 20 or get16(packet) != port or get16(packet[2..]) != local) return null;
        const size = @as(usize, packet[12] >> 4) * 4;
        if (size < 20 or size > packet.len) return null;
        var seg = Segment{
            .seq = get32(packet[4..]),
            .next = get32(packet[8..]),
            .flags = packet[13],
            .window = get16(packet[14..]),
            .data = packet[size..],
        };
        var opts = packet[20..size];
        while (opts.len > 0) {
            if (opts[0] == 0) break;
            if (opts[0] == 1) {
                opts = opts[1..];
                continue;
            }
            if (opts.len < 2 or opts[1] < 2 or opts[1] > opts.len) return null;
            if (opts[0] == 2) {
                if (opts[1] != 4 or get16(opts[2..]) == 0) return null;
                seg.mss = @min(max_segment, get16(opts[2..]));
            }
            opts = opts[opts[1]..];
        }
        return seg;
    }
};

fn header(out: []u8, local: u16, port: u16, seq: u32, next: u32, flags: u8, window: u16) usize {
    @memset(out[0..20], 0);
    put16(out, local);
    put16(out[2..], port);
    put32(out[4..], seq);
    if (flags & ack != 0) put32(out[8..], next);
    out[12] = 5 << 4;
    out[13] = flags;
    put16(out[14..], window);
    if (flags & syn == 0) return 20;
    out[12] = 6 << 4;
    put16(out[20..], 0x0204);
    put16(out[22..], max_segment);
    return 24;
}

/// Retain just enough state to acknowledge a retransmitted FIN after close.
pub const TimeWait = struct {
    target: u32,
    port: u16,
    local: u16,
    seq: u32,
    next: u32,
    expires: u64,

    /// Only the same peer's final sequence number can elicit this ACK.
    pub fn reply(self: *TimeWait, sender: u32, packet: []const u8, now: u64, out: []u8) usize {
        if (now >= self.expires or sender != self.target) return 0;
        const seg = Segment.parse(packet, self.port, self.local) orelse return 0;
        if (seg.flags & (syn | rst | fin | ack) != fin | ack or seg.next != self.seq or
            seg.seq +% @as(u32, @intCast(seg.data.len)) +% 1 != self.next) return 0;
        self.expires = now + 120_000_000;
        return header(out, self.local, self.port, self.seq, self.next, ack, 0);
    }
};

/// Validated passive open. No allocation occurs until the segment passes
/// option, flag, length and port checks and the listener has capacity.
pub const Opening = struct {
    remote: u16,
    local: u16,
    next: u32,
    mss: u16,
    window: u16,

    /// Extracts a plain SYN. TCP Fast Open is not negotiated.
    pub fn parse(packet: []const u8) ?Opening {
        if (packet.len < 20) return null;
        const remote = get16(packet);
        const local = get16(packet[2..]);
        if (remote == 0 or local == 0) return null;
        const seg = Segment.parse(packet, remote, local) orelse return null;
        if (seg.flags & (syn | fin | ack | rst) != syn or seg.data.len != 0) return null;
        return .{ .remote = remote, .local = local, .next = seg.seq +% 1, .mss = seg.mss, .window = seg.window };
    }

    /// Reject a SYN to a closed port without reserving a stream.
    pub fn refuse(self: Opening, out: []u8) usize {
        return header(out, self.local, self.remote, 0, self.next, rst | ack, 0);
    }
};

/// The two FIN directions are independent. A peer may send more bytes
/// after our write shutdown, or accept data after sending its own FIN.
pub const Client = struct {
    target: u32,
    port: u16,
    local: u16,
    buffers: *Buffers,
    passive: bool = false,
    connected: bool = false,
    failed: ?Failure = null,
    peer_fin: bool = false,
    read_shutdown: bool = false,
    sent_fin: bool = false,
    fin_pending: bool = false,
    buffered: usize = 0,
    peer_mss: u16 = 536,
    peer_window: u16 = 0,
    una: u32 = 0,
    snd: u32 = 0,
    rcv: u32 = 0,
    deadline: u64 = 0,
    retries: u8 = 0,

    /// SYN, FIN and data each consume sequence space.
    pub fn outstanding(self: *const Client) bool {
        return self.una != self.snd;
    }

    /// A clean close requires acknowledgment in both directions.
    pub fn complete(self: *const Client) bool {
        return self.sent_fin and self.peer_fin and !self.outstanding() and self.failed == null;
    }

    /// Save final acknowledgment state before reclaiming the stream buffers.
    pub fn timeWait(self: *const Client, now: u64) TimeWait {
        return .{
            .target = self.target,
            .port = self.port,
            .local = self.local,
            .seq = self.snd,
            .next = self.rcv,
            .expires = now + 120_000_000,
        };
    }

    fn emit(self: *const Client, seq: u32, flags: u8, out: []u8) usize {
        return header(out, self.local, self.port, seq, self.rcv, flags, @intCast(receive_window - self.buffered));
    }

    fn transmit(self: *const Client, out: []u8) usize {
        if (!self.connected) return self.emit(self.una, if (self.passive) syn | ack else syn, out);
        if (self.sent_fin) return self.emit(self.una, fin | ack, out);
        const n = self.snd -% self.una;
        const offset = self.emit(self.una, psh | ack, out);
        @memcpy(out[offset..][0..n], self.buffers.send[0..n]);
        return offset + n;
    }

    fn start(self: *Client, n: u32, now: u64, out: []u8) usize {
        std.debug.assert(!self.outstanding() and n != 0);
        self.snd +%= n;
        self.deadline = now + initial_rto;
        self.retries = 0;
        return self.transmit(out);
    }

    /// Begins the active open once address resolution succeeds.
    pub fn open(self: *Client, iss: u32, now: u64, out: []u8) usize {
        self.una = iss;
        self.snd = iss;
        return self.start(1, now, out);
    }

    /// Enters SYN-RECEIVED. Retransmission uses the original SYN-ACK.
    pub fn answer(self: *Client, request: Opening, iss: u32, now: u64, out: []u8) usize {
        self.passive = true;
        self.rcv = request.next;
        self.peer_mss = request.mss;
        self.peer_window = request.window;
        return self.open(iss, now, out);
    }

    /// Largest write currently possible without exceeding the advertised window.
    pub fn writable(self: *const Client) usize {
        if (!self.connected or self.sent_fin or self.fin_pending or self.outstanding() or self.failed != null) return 0;
        return @min(self.peer_mss, self.peer_window);
    }

    /// Retains one segment until the peer acknowledges every byte.
    pub fn write(self: *Client, bytes: []const u8, now: u64, out: []u8) usize {
        std.debug.assert(bytes.len <= self.writable());
        @memcpy(self.buffers.send[0..bytes.len], bytes);
        return self.start(@intCast(bytes.len), now, out);
    }

    /// Queue FIN behind the last nonblocking write. Its retained bytes and
    /// retransmission timer remain valid until the final data ACK arrives.
    pub fn shutdown(self: *Client, now: u64, out: []u8) usize {
        std.debug.assert(self.connected and !self.sent_fin);
        if (self.outstanding()) {
            self.fin_pending = true;
            return 0;
        }
        self.fin_pending = false;
        self.sent_fin = true;
        return self.start(1, now, out);
    }

    /// Reopens the advertised receive window only after successful usercopy.
    pub fn consume(self: *Client, count: usize, out: []u8) usize {
        self.buffered -= count;
        mem.copyForwards(u8, self.buffers.recv[0..self.buffered], self.buffers.recv[count..][0..self.buffered]);
        if (self.peer_fin or self.failed != null) return 0;
        return self.emit(self.snd, ack, out);
    }

    /// Stop delivering bytes while continuing to ACK the peer. The reserved
    /// prefix remains physically intact if a read is copying it on another CPU.
    pub fn shutdownRead(self: *Client, out: []u8) usize {
        if (self.read_shutdown) return 0;
        self.read_shutdown = true;
        self.buffered = 0;
        return if (self.peer_fin) 0 else self.emit(self.snd, ack, out);
    }

    /// Abort a discarded stream with undelivered data or an expired close.
    pub fn abort(self: *Client, out: []u8) usize {
        self.failed = error.ConnectionReset;
        return self.emit(self.snd, rst | ack, out);
    }

    /// Retries at one and three seconds, then fails at seven seconds.
    pub fn tick(self: *Client, now: u64, out: []u8) usize {
        if (self.failed != null or !self.outstanding() or now < self.deadline) return 0;
        if (self.retries == 2) {
            self.failed = error.TimedOut;
            return if (self.connected) self.emit(self.snd, rst | ack, out) else 0;
        }
        self.retries += 1;
        self.deadline = now + (@as(u64, initial_rto) << @intCast(self.retries));
        return self.transmit(out);
    }

    fn acknowledge(self: *Client, seg: Segment, now: u64) void {
        // Both ends wrap. Limit the acknowledged distance to actual flight
        // size before using either sequence difference as a buffer index.
        const advance = seg.next -% self.una;
        if (advance > self.snd -% self.una) return;
        self.peer_window = seg.window;
        if (advance == 0) return;
        const left = self.snd -% seg.next;
        if (left > 0) {
            mem.copyForwards(u8, self.buffers.send[0..left], self.buffers.send[advance..][0..left]);
            self.deadline = now + initial_rto;
            self.retries = 0;
        }
        self.una = seg.next;
    }

    /// Accepts contiguous bytes only. Gaps and duplicates get a cumulative ACK.
    /// Sequence comparisons wrap in the 32-bit TCP sequence space.
    pub fn receive(self: *Client, packet: []const u8, now: u64, out: []u8) usize {
        if (self.failed != null) return 0;
        const seg = Segment.parse(packet, self.port, self.local) orelse return 0;
        var reply = false;
        if (self.passive and !self.connected) {
            if (seg.flags & rst != 0) {
                if (seg.seq == self.rcv) self.failed = error.ConnectionReset;
                return 0;
            }
            if (seg.flags & syn != 0) {
                if (seg.seq +% 1 == self.rcv and Opening.parse(packet) != null) return self.transmit(out);
                return 0;
            }
            if (seg.flags & ack == 0 or seg.next != self.snd or seg.seq != self.rcv) return 0;
            self.connected = true;
            self.una = self.snd;
            self.peer_window = seg.window;
            // The third handshake packet may already carry data or FIN.
        } else if (!self.connected) {
            if (!self.outstanding() or seg.flags & ack == 0 or seg.next != self.snd) return 0;
            if (seg.flags & rst != 0) {
                self.failed = error.ConnectionRefused;
                return 0;
            }
            if (seg.flags & (syn | fin) != syn) return 0;
            self.connected = true;
            self.una = self.snd;
            self.rcv = seg.seq +% 1;
            self.peer_mss = seg.mss;
            self.peer_window = seg.window;
            reply = true;
        } else {
            if (seg.flags & rst != 0) {
                if (seg.seq == self.rcv and !self.complete()) self.failed = error.ConnectionReset;
                return 0;
            }
            if (seg.flags & ack == 0) return 0;
            if (seg.flags & syn != 0 or before(self.rcv, seg.seq) or before(self.snd, seg.next))
                return self.emit(self.snd, ack, out);
            if (seg.seq == self.rcv) self.acknowledge(seg, now);
        }
        const seq = if (seg.flags & syn != 0) seg.seq +% 1 else seg.seq;
        const skip = self.rcv -% seq;
        if (skip > seg.data.len or self.peer_fin) {
            if (self.fin_pending and !self.outstanding()) return self.shutdown(now, out);
            return if (seg.data.len != 0 or seg.flags & fin != 0 or skip != 0) self.emit(self.snd, ack, out) else 0;
        }
        const data = seg.data[skip..];
        const count = @min(data.len, receive_window - self.buffered);
        if (count > 0) {
            if (!self.read_shutdown) {
                @memcpy(self.buffers.recv[self.buffered..][0..count], data[0..count]);
                self.buffered += count;
            }
            self.rcv +%= @intCast(count);
        }
        if (seg.flags & fin != 0 and count == data.len and self.buffered < receive_window) {
            self.rcv +%= 1;
            self.peer_fin = true;
        }
        if (self.fin_pending and !self.outstanding()) return self.shutdown(now, out);
        reply = reply or seg.data.len != 0 or seg.flags & fin != 0;
        return if (reply) self.emit(self.snd, ack, out) else 0;
    }
};

const t = std.testing;

fn testClient(buffers: *Buffers) Client {
    return .{ .target = 0x0a000202, .port = 80, .local = 50123, .buffers = buffers };
}

fn handshake(c: *Client, incoming: []u8, out: []u8) !void {
    try t.expectEqual(24, c.open(0xfffffffe, 0, out));
    const size = header(incoming, 80, 50123, 0xfffffffc, 0xffffffff, syn | ack, 4096);
    try t.expectEqual(20, c.receive(incoming[0..size], 10, out));
    try t.expect(c.connected and !c.outstanding());
    try t.expectEqual(0xfffffffd, get32(out[8..]));
    try t.expectEqual(max_segment, c.writable());
}

test "TCP recovers lost SYN and partial data ACK across sequence wrap" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var out: [1480]u8 = undefined;
    var peer: [1480]u8 = undefined;
    _ = c.open(0xfffffffe, 0, &out);
    const first_syn = out[0..24].*;
    try t.expectEqual(0, c.tick(999999, &out));
    try t.expectEqual(24, c.tick(1000000, &out));
    try t.expectEqualSlices(u8, &first_syn, out[0..24]);
    _ = header(&peer, 80, 50123, 20, 0xffffffff, syn | ack, 10);
    peer[21] = 0;
    try t.expectEqual(0, c.receive(peer[0..24], 1000001, &out));
    peer[21] = 4;
    _ = c.receive(peer[0..24], 1000002, &out);
    try t.expectEqual(10, c.writable());
    try t.expectEqual(26, c.write("abcdef", 1000003, &out));
    try t.expectEqual(5, c.snd);
    _ = header(&peer, 80, 50123, 21, 7, ack, 4096);
    _ = c.receive(peer[0..20], 1000004, &out);
    try t.expectEqual(0xffffffff, c.una);
    put32(peer[8..], 1);
    _ = c.receive(peer[0..20], 1000005, &out);
    try t.expectEqual(24, c.tick(2000005, &out));
    try t.expectEqual(1, get32(out[4..]));
    try t.expectEqualStrings("cdef", out[20..24]);
    put32(peer[8..], 5);
    _ = c.receive(peer[0..20], 2000006, &out);
    try t.expect(!c.outstanding());
    try t.expectEqual(0, c.tick(9000000, &out));
}

test "TCP orders overlapping data, discards gaps and handles peer-first close" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var out: [1480]u8 = undefined;
    var peer: [1480]u8 = undefined;
    try handshake(&c, &peer, &out);
    _ = header(&peer, 80, 50123, 1, c.snd, ack, 4096);
    @memcpy(peer[20..24], "abcd");
    try t.expectEqual(20, c.receive(peer[0..24], 20, &out));
    try t.expectEqual(0, c.buffered);
    put32(peer[4..], c.rcv);
    _ = c.receive(peer[0..24], 21, &out);
    _ = c.receive(peer[0..24], 22, &out);
    try t.expectEqual(4, c.buffered);
    put32(peer[4..], 0xffffffff);
    @memcpy(peer[20..24], "cdef");
    peer[13] |= fin;
    _ = c.receive(peer[0..24], 23, &out);
    try t.expectEqualStrings("abcdef", buffers.recv[0..c.buffered]);
    try t.expect(c.peer_fin and !c.complete());
    _ = c.consume(3, &out);
    try t.expectEqualStrings("def", buffers.recv[0..c.buffered]);
    _ = c.shutdown(24, &out);
    try t.expectEqual(20, c.tick(1000024, &out));
    try t.expectEqual(fin | ack, out[13]);
    _ = header(&peer, 80, 50123, c.rcv, c.snd, ack, 4096);
    _ = c.receive(peer[0..20], 1000025, &out);
    try t.expect(c.complete());
}

test "TCP bounds retries, checks reset sequence and honors zero windows" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var out: [1480]u8 = undefined;
    var peer: [1480]u8 = undefined;
    _ = c.open(123, 0, &out);
    try t.expectEqual(24, c.tick(1000000, &out));
    try t.expectEqual(0, c.tick(2999999, &out));
    try t.expectEqual(24, c.tick(3000000, &out));
    try t.expectEqual(0, c.tick(7000000, &out));
    try t.expectEqual(error.TimedOut, c.failed.?);
    c = testClient(&buffers);
    _ = c.open(123, 0, &out);
    _ = header(&peer, 80, 50123, 0, 123, rst | ack, 0);
    _ = c.receive(peer[0..20], 1, &out);
    try t.expect(c.failed == null);
    put32(peer[8..], 124);
    _ = c.receive(peer[0..20], 2, &out);
    try t.expectEqual(error.ConnectionRefused, c.failed.?);
    c = testClient(&buffers);
    try handshake(&c, &peer, &out);
    _ = header(&peer, 80, 50123, c.rcv, c.snd, ack, 0);
    _ = c.receive(peer[0..20], 11, &out);
    try t.expectEqual(0, c.writable());
    put16(peer[14..], 100);
    _ = c.receive(peer[0..20], 12, &out);
    try t.expectEqual(100, c.writable());
    peer[13] = rst;
    put32(peer[4..], 1);
    _ = c.receive(peer[0..20], 13, &out);
    try t.expect(c.failed == null);
    put32(peer[4..], c.rcv);
    _ = c.receive(peer[0..20], 14, &out);
    try t.expectEqual(error.ConnectionReset, c.failed.?);
}

test "read shutdown preserves a reserved prefix, discards future bytes and permits writes" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var out: [1480]u8 = undefined;
    var peer: [1480]u8 = undefined;
    try handshake(&c, &peer, &out);
    _ = header(&peer, 80, 50123, c.rcv, c.snd, ack, 512);
    @memcpy(peer[20..24], "keep");
    _ = c.receive(peer[0..24], 20, &out);
    try t.expectEqual(4, c.buffered);
    try t.expectEqual(20, c.shutdownRead(&out));
    try t.expectEqual(0, c.shutdownRead(&out));
    const seq = c.rcv;
    _ = header(&peer, 80, 50123, seq, c.snd, fin | ack, 512);
    @memcpy(peer[20..24], "drop");
    try t.expectEqual(20, c.receive(peer[0..24], 21, &out));
    try t.expectEqual(seq +% 5, get32(out[8..]));
    try t.expectEqualStrings("keep", buffers.recv[0..4]);
    try t.expect(c.peer_fin and c.buffered == 0);
    try t.expectEqual(512, c.writable());
    try t.expectEqual(23, c.write("abc", 30, &out));
}

test "passive open retries SYN-ACK and validates final ACK with data and FIN" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var rx: [1480]u8 = undefined;
    var tx: [1480]u8 = undefined;
    const size = header(&rx, c.port, c.local, 0xffffffff, 0, syn, 1024);
    const opening = Opening.parse(rx[0..size]).?;
    try t.expectEqual(24, c.answer(opening, 200, 0, &tx));
    try t.expectEqual(0, c.rcv);
    try t.expectEqual(syn | ack, tx[13]);
    const first = tx[0..24].*;
    try t.expectEqual(24, c.receive(rx[0..size], 10, &tx));
    try t.expectEqualSlices(u8, &first, tx[0..24]);
    try t.expectEqual(24, c.tick(1_000_000, &tx));
    try t.expectEqualSlices(u8, &first, tx[0..24]);
    _ = header(&rx, c.port, c.local, 0, 200, ack, 512);
    _ = c.receive(rx[0..20], 1_000_001, &tx);
    _ = header(&rx, c.port, c.local, 1, 201, ack, 512);
    _ = c.receive(rx[0..20], 1_000_002, &tx);
    try t.expect(!c.connected);
    _ = header(&rx, c.port, c.local, 0, 201, ack | fin, 512);
    @memcpy(rx[20..23], "abc");
    try t.expectEqual(20, c.receive(rx[0..23], 1_000_003, &tx));
    try t.expect(c.connected and c.peer_fin and !c.outstanding());
    try t.expectEqual(4, c.rcv);
    try t.expectEqualStrings("abc", buffers.recv[0..c.buffered]);
    try t.expectEqual(512, c.writable());
}

test "passive SYN rejects malformed options and reset only cancels a matching sequence" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var rx: [64]u8 = undefined;
    var tx: [64]u8 = undefined;
    _ = header(&rx, c.port, c.local, 99, 0, syn, 1024);
    const request = Opening.parse(rx[0..24]).?;
    rx[21] = 1;
    try t.expect(Opening.parse(rx[0..24]) == null);
    _ = c.answer(request, 500, 0, &tx);
    _ = header(&rx, c.port, c.local, 101, 0, rst, 0);
    _ = c.receive(rx[0..20], 1, &tx);
    try t.expect(c.failed == null);
    put32(rx[4..], 100);
    _ = c.receive(rx[0..20], 2, &tx);
    try t.expectEqual(error.ConnectionReset, c.failed.?);
}

test "nonblocking shutdown queues FIN behind partial ACKs and peer EOF" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    try t.expectEqual(24, c.write("test", 11, &tx));
    try t.expectEqual(0, c.shutdown(12, &tx));
    try t.expect(c.fin_pending and !c.sent_fin);
    _ = header(&rx, c.port, c.local, c.rcv, c.snd -% 2, ack | fin, 4096);
    try t.expectEqual(20, c.receive(rx[0..20], 13, &tx));
    try t.expect(c.peer_fin and c.fin_pending and c.writable() == 0);
    try t.expectEqual(22, c.tick(1_000_020, &tx));
    try t.expectEqualStrings("st", tx[20..22]);
    const last = c.snd;
    _ = header(&rx, c.port, c.local, c.rcv, last, ack, 4096);
    try t.expectEqual(20, c.receive(rx[0..20], 1_000_021, &tx));
    try t.expectEqual(fin | ack, tx[13]);
    try t.expectEqual(last, get32(tx[4..]));
    try t.expect(c.sent_fin and !c.fin_pending);
    _ = header(&rx, c.port, c.local, c.rcv, c.snd, ack, 4096);
    try t.expectEqual(0, c.receive(rx[0..20], 1_000_022, &tx));
    try t.expect(c.complete());
}
