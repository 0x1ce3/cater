//! Layer 3 TCP handshakes and ordered byte streams. The interface mutex
//! serializes all transitions. The network layer verifies the pseudo-header checksum.
//! Per-flow rings bound unacknowledged sends and sparse receive data.

const std = @import("std");
const mem = std.mem;
const fin = 0x01;
const syn = 0x02;
const rst = 0x04;
const psh = 0x08;
const ack = 0x10;
const initial_rto = 1_000_000;
const max_segment = 1460;
const min_rto = 200_000;
const max_rto = 4_000_000;
// A power of two keeps sender ring indexing continuous at sequence wrap.
const send_capacity = 16 * 1024;
/// Receive bytes per flow, including out-of-order data.
pub const receive_window = 12 * 1024;

/// Storage belongs to the connection for its entire lifetime.
pub const Buffers = struct {
    send: [send_capacity]u8 = undefined,
    present: [receive_window / 64]std.bit_set.Static(64) = undefined,
    recv: [receive_window]u8 = undefined,
};

/// Terminal transport errors survive until the caller releases its handle.
pub const Failure = error{ ConnectionRefused, ConnectionReset, TimedOut, WouldBlock, NetworkUnreachable, HostUnreachable, AddressNotAvailable };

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
    mss: u16 = 0,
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
    port: u16,
    local: u16,
    seq: u32,
    next: u32,
    expires: u64,

    /// Only the same peer's final sequence number can elicit this ACK.
    pub fn reply(self: *TimeWait, packet: []const u8, now: u64, out: []u8) usize {
        if (now >= self.expires) return 0;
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
    // The IP family sets both limits before emitting or accepting a SYN.
    local_mss: u16 = max_segment,
    default_mss: u16 = 536,
    peer_mss: u16 = 536,
    peer_window: u16 = 0,
    una: u32 = 0,
    snd: u32 = 0,
    rcv: u32 = 0,
    deadline: u64 = 0,
    retries: u8 = 0,
    expires: u64 = 0,
    head: usize = 0,
    sparse: usize = 0,
    fin_seq: ?u32 = null,
    window_seq: u32 = 0,
    cwnd: u32 = 0,
    threshold: u32 = send_capacity,
    credit: u32 = 0,
    duplicates: u8 = 0,
    recovery: ?u32 = null,
    sample_start: ?u64 = null,
    sample_end: u32 = 0,
    ambiguous_until: ?u32 = null,
    timeout_end: ?u32 = null,
    srtt: u64 = 0,
    variation: u64 = 0,
    rto: u64 = initial_rto,
    retransmits: u32 = 0,
    probes: u32 = 0,
    reordered: u32 = 0,
    peak_flight: u32 = 0,
    acked: u64 = 0,
    received: u64 = 0,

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
            .port = self.port,
            .local = self.local,
            .seq = self.snd,
            .next = self.rcv,
            .expires = now + 120_000_000,
        };
    }

    /// Respect both the path and the peer, including a SYN without MSS.
    pub fn setMss(self: *Client, local: u16, fallback: u16) void {
        std.debug.assert(local != 0 and local <= max_segment and fallback != 0);
        self.local_mss = local;
        self.default_mss = fallback;
        self.peer_mss = @min(if (self.connected or self.passive) self.peer_mss else fallback, local);
    }

    fn negotiate(self: *Client, mss: u16) void {
        self.peer_mss = @min(self.local_mss, if (mss == 0) self.default_mss else mss);
    }

    fn emit(self: *const Client, seq: u32, flags: u8, out: []u8) usize {
        const size = header(out, self.local, self.port, seq, self.rcv, flags, @intCast(receive_window - self.buffered));
        if (flags & syn != 0) put16(out[22..], self.local_mss);
        return size;
    }

    fn arm(self: *Client, now: u64) void {
        self.retries = 0;
        self.deadline = now + self.rto;
        self.expires = now + 7_000_000;
    }

    fn retransmit(self: *Client, out: []u8) usize {
        self.retransmits +|= 1;
        if (!self.connected) return self.emit(self.una, if (self.passive) syn | ack else syn, out);
        if (self.sent_fin) return self.emit(self.una, fin | ack, out);
        // An ACK for retransmitted data cannot identify which send it timed.
        self.sample_start = null;
        self.ambiguous_until = self.snd;
        const n = @min(self.snd -% self.una, self.peer_mss, @max(self.peer_window, 1));
        const offset = self.emit(self.una, psh | ack, out);
        const start = self.una % send_capacity;
        const first = @min(n, send_capacity - start);
        @memcpy(out[offset..][0..first], self.buffers.send[start..][0..first]);
        @memcpy(out[offset + first ..][0 .. n - first], self.buffers.send[0 .. n - first]);
        return offset + n;
    }

    /// Begins the active open once address resolution succeeds.
    pub fn open(self: *Client, iss: u32, now: u64, out: []u8) usize {
        self.buffers.present = @splat(.empty);
        self.una = iss;
        self.snd = iss +% 1;
        self.arm(now);
        return self.emit(iss, if (self.passive) syn | ack else syn, out);
    }

    /// Enters SYN-RECEIVED. Retransmission uses the original SYN-ACK.
    pub fn answer(self: *Client, request: Opening, iss: u32, now: u64, out: []u8) usize {
        self.passive = true;
        self.rcv = request.next;
        self.negotiate(request.mss);
        self.peer_window = request.window;
        return self.open(iss, now, out);
    }

    fn establish(self: *Client, seg: Segment, now: u64) void {
        self.connected = true;
        self.rto = initial_rto;
        self.una = self.snd;
        self.peer_window = seg.window;
        self.window_seq = seg.seq;
        self.retries = 0;
        self.cwnd = if (self.retransmits == 0) 4 * self.peer_mss else self.peer_mss;
        self.deadline = now + self.rto;
    }

    /// State affecting a blocked reader, writer or handshake. Duplicate
    /// packets and incomplete out-of-order ranges leave these values intact.
    pub fn progress(self: *const Client) [6]u32 {
        return .{ self.una, self.rcv, @intCast(self.writable()), @intFromBool(self.connected), @intFromBool(self.failed != null), @intFromBool(self.sent_fin) };
    }

    /// Credit for the next packet, shared by poll and both write paths.
    pub fn writable(self: *const Client) usize {
        if (!self.connected or self.sent_fin or self.fin_pending or self.failed != null) return 0;
        const limit = @min(self.peer_window, self.cwnd, send_capacity);
        return @min(self.peer_mss, limit -| (self.snd -% self.una));
    }

    /// Retain bytes by sequence number until cumulatively acknowledged.
    /// Only the oldest unacknowledged byte controls the retransmission clock.
    pub fn write(self: *Client, bytes: []const u8, now: u64, out: []u8) usize {
        std.debug.assert(bytes.len != 0 and bytes.len <= self.writable());
        if (!self.outstanding()) {
            if (now >= self.deadline) self.cwnd = @min(self.cwnd, 4 * self.peer_mss);
            self.arm(now);
        }
        const start = self.snd % send_capacity;
        const first = @min(bytes.len, send_capacity - start);
        @memcpy(self.buffers.send[start..][0..first], bytes[0..first]);
        @memcpy(self.buffers.send[0 .. bytes.len - first], bytes[first..]);
        const offset = self.emit(self.snd, psh | ack, out);
        @memcpy(out[offset..][0..bytes.len], bytes);
        self.snd +%= @intCast(bytes.len);
        if (self.sample_start == null and self.ambiguous_until == null) {
            self.sample_start = now;
            self.sample_end = self.snd;
        }
        self.peak_flight = @max(self.peak_flight, self.snd -% self.una);
        return offset + bytes.len;
    }

    /// A FIN consumes one byte of peer credit and follows all retained data.
    pub fn shutdown(self: *Client, now: u64, out: []u8) usize {
        std.debug.assert(self.connected and !self.sent_fin);
        if (self.outstanding() or self.peer_window == 0) {
            self.fin_pending = true;
            return 0;
        }
        self.fin_pending = false;
        self.sent_fin = true;
        self.snd +%= 1;
        self.arm(now);
        return self.emit(self.una, fin | ack, out);
    }

    /// The reader pins this contiguous prefix until consume or a copy fault.
    pub fn readable(self: *const Client) []const u8 {
        return self.buffers.recv[self.head..][0..@min(self.buffered, receive_window - self.head)];
    }

    /// Reopens the advertised receive window only after successful usercopy.
    pub fn consume(self: *Client, count: usize, out: []u8) usize {
        std.debug.assert(count <= self.buffered);
        self.head = (self.head + count) % receive_window;
        self.buffered -= count;
        if (self.peer_fin or self.failed != null) return 0;
        return self.emit(self.snd, ack, out);
    }

    /// Stop delivering bytes while continuing to ACK the peer. The reserved
    /// prefix remains physically intact if a read is copying it on another CPU.
    pub fn shutdownRead(self: *Client, out: []u8) usize {
        if (self.read_shutdown) return 0;
        self.read_shutdown = true;
        self.head = (self.head + self.buffered) % receive_window;
        self.buffered = 0;
        return if (self.peer_fin) 0 else self.emit(self.snd, ack, out);
    }

    /// Abort a discarded stream with undelivered data or an expired close.
    pub fn abort(self: *Client, out: []u8) usize {
        self.failed = error.ConnectionReset;
        return self.emit(self.snd, rst | ack, out);
    }

    fn loss(self: *Client) void {
        self.threshold = @max((self.snd -% self.una) / 2, 2 * self.peer_mss);
        self.credit = 0;
    }

    /// Back off the oldest packet independently of new writes. A lost
    /// window update can be recovered by soliciting an ACK at SND.NXT-1.
    pub fn tick(self: *Client, now: u64, out: []u8) usize {
        if (self.failed != null) return 0;
        if (self.outstanding() and now >= self.expires) {
            self.failed = error.TimedOut;
            return if (self.connected) self.emit(self.snd, rst | ack, out) else 0;
        }
        if (now < self.deadline) return 0;
        if (!self.outstanding()) {
            if (!self.connected or self.sent_fin or self.peer_window != 0) return 0;
            self.deadline = now + initial_rto;
            self.probes +|= 1;
            return self.emit(self.snd -% 1, ack, out);
        }
        if (self.connected and !self.sent_fin and self.peer_window != 0) {
            if (self.retries == 0) self.loss();
            self.cwnd = self.peer_mss;
            self.recovery = null;
            self.timeout_end = self.snd;
            self.duplicates = 0;
        } else if (self.connected and !self.sent_fin) {
            self.probes +|= 1;
        }
        self.retries +|= 1;
        self.rto = @min(self.rto * 2, max_rto);
        self.deadline = now + self.rto;
        return self.retransmit(out);
    }

    fn sample(self: *Client, now: u64) void {
        const start = self.sample_start orelse return;
        if (before(self.una, self.sample_end)) return;
        self.sample_start = null;
        const elapsed = std.math.clamp(now -| start, 1, max_rto);
        if (self.srtt == 0) {
            self.srtt = elapsed;
            self.variation = elapsed / 2;
        } else {
            const diff = @max(self.srtt, elapsed) - @min(self.srtt, elapsed);
            self.variation = (3 * self.variation + diff) / 4;
            self.srtt = (7 * self.srtt + elapsed) / 8;
        }
        self.rto = std.math.clamp(self.srtt + @max(50_000, 4 * self.variation), min_rto, max_rto);
    }

    fn grow(self: *Client, advance: u32) void {
        if (self.cwnd >= send_capacity) return;
        if (self.cwnd < self.threshold) {
            self.cwnd += @min(advance, self.peer_mss);
        } else {
            self.credit += advance;
            if (self.credit >= self.cwnd) {
                self.credit -= self.cwnd;
                self.cwnd += self.peer_mss;
            }
        }
        self.cwnd = @min(self.cwnd, send_capacity);
    }

    // Returns true when the same reply should also retransmit the oldest gap.
    fn acknowledge(self: *Client, seg: Segment, now: u64) bool {
        const advance = seg.next -% self.una;
        if (advance > self.snd -% self.una) return false;
        const old_window = self.peer_window;
        // Only a fresh sequence may change the advertised window. A stale
        // ACK must never resurrect bytes that already left the send ring.
        if (!before(seg.seq, self.window_seq)) {
            self.window_seq = seg.seq;
            self.peer_window = seg.window;
            if (seg.window == 0 and old_window != 0 and !self.outstanding()) self.deadline = now + self.rto;
        } else {
            self.peer_window -|= @intCast(advance);
        }
        if (advance == 0) {
            if (!self.outstanding() or self.sent_fin or self.timeout_end != null or seg.data.len != 0 or seg.flags & fin != 0 or
                seg.window == 0 or seg.window != old_window or seg.seq != self.rcv) return false;
            self.duplicates +|= 1;
            if (self.recovery != null) {
                self.cwnd = @min(send_capacity, self.cwnd + self.peer_mss);
            } else if (self.duplicates == 3) {
                self.loss();
                self.cwnd = @min(send_capacity, self.threshold + 3 * self.peer_mss);
                self.recovery = self.snd;
                self.deadline = now + self.rto;
                return true;
            }
            return false;
        }
        self.duplicates = 0;
        self.una = seg.next;
        self.sample(now);
        if (self.ambiguous_until) |end| {
            if (!before(self.una, end)) self.ambiguous_until = null;
        }
        self.arm(now);
        if (self.sent_fin) return false;
        self.acked +|= advance;
        if (self.recovery) |end| {
            // A partial ACK identifies the next hole in the same flight.
            if (before(self.una, end)) {
                self.cwnd = self.threshold + self.peer_mss;
                return true;
            }
            self.recovery = null;
            self.cwnd = self.threshold;
        } else self.grow(advance);
        if (self.timeout_end) |end| {
            // Several consecutive drops may generate no duplicate ACKs.
            // Clock one repair per partial ACK through the original flight.
            if (before(self.una, end)) return self.peer_window != 0;
            self.timeout_end = null;
        }
        return false;
    }

    fn advanceRead(self: *Client, n: usize) void {
        self.rcv +%= @intCast(n);
        self.received +|= n;
        if (self.read_shutdown) {
            self.head = (self.head + n) % receive_window;
        } else self.buffered += n;
    }

    fn reassemble(self: *Client, seq: u32, seg: Segment) void {
        const skip = if (before(seq, self.rcv)) self.rcv -% seq else 0;
        if (skip > seg.data.len or self.peer_fin) return;
        const gap = (seq +% skip) -% self.rcv;
        const space = receive_window - self.buffered;
        if (gap >= space) return;
        const data = seg.data[skip..];
        if (seg.flags & fin != 0 and gap + data.len < space and self.fin_seq == null)
            self.fin_seq = seq +% @as(u32, @intCast(seg.data.len));
        const limit = if (self.fin_seq) |end| end -% self.rcv else space;
        const n = @min(data.len, limit -| gap);
        const tail = (self.head + self.buffered) % receive_window;
        if (gap == 0 and self.sparse == 0) {
            // The in-order path needs at most two copies across ring wrap.
            if (!self.read_shutdown) {
                const first = @min(n, receive_window - tail);
                @memcpy(self.buffers.recv[tail..][0..first], data[0..first]);
                @memcpy(self.buffers.recv[0 .. n - first], data[first..n]);
            }
            self.advanceRead(n);
        } else {
            // Presence bits refer to physical slots. Consuming a prefix
            // moves the head without moving holes or the caller's pinned data.
            var added: usize = 0;
            for (data[0..n], 0..) |byte, i| {
                const index = (tail + gap + i) % receive_window;
                const word = &self.buffers.present[index / 64];
                if (word.isSet(index % 64)) continue;
                if (!self.read_shutdown) self.buffers.recv[index] = byte;
                word.set(index % 64);
                added += 1;
            }
            self.sparse += added;
            if (added > 0 and gap != 0) self.reordered +|= 1;
            var ready: usize = 0;
            while (ready < limit and ready < self.sparse) : (ready += 1) {
                const index = (tail + ready) % receive_window;
                const word = &self.buffers.present[index / 64];
                if (!word.isSet(index % 64)) break;
                word.unset(index % 64);
            }
            self.sparse -= ready;
            self.advanceRead(ready);
        }
        if (self.fin_seq == self.rcv) {
            self.rcv +%= 1;
            self.peer_fin = true;
            self.sparse = 0;
        }
    }

    /// Accept in-window data and ACK only the contiguous prefix. A FIN
    /// behind a gap remains pending until the missing bytes arrive.
    pub fn receive(self: *Client, packet: []const u8, now: u64, out: []u8) usize {
        if (self.failed != null) return 0;
        const seg = Segment.parse(packet, self.port, self.local) orelse return 0;
        var reply = seg.data.len != 0 or seg.flags & fin != 0;
        var fast = false;
        if (self.passive and !self.connected) {
            if (seg.flags & rst != 0) {
                if (seg.seq == self.rcv) self.failed = error.ConnectionReset;
                return 0;
            }
            if (seg.flags & syn != 0) {
                if (seg.seq +% 1 == self.rcv and Opening.parse(packet) != null) return self.retransmit(out);
                return 0;
            }
            if (seg.flags & ack == 0 or seg.next != self.snd or seg.seq != self.rcv) return 0;
            self.establish(seg, now);
        } else if (!self.connected) {
            if (!self.outstanding() or seg.flags & ack == 0 or seg.next != self.snd) return 0;
            if (seg.flags & rst != 0) {
                self.failed = error.ConnectionRefused;
                return 0;
            }
            if (seg.flags & (syn | fin) != syn) return 0;
            self.rcv = seg.seq +% 1;
            self.negotiate(seg.mss);
            self.establish(seg, now);
            reply = true;
        } else {
            if (seg.flags & rst != 0) {
                if (seg.seq == self.rcv and !self.complete()) self.failed = error.ConnectionReset;
                return 0;
            }
            if (seg.flags & ack == 0) return 0;
            if (seg.flags & syn != 0 or before(self.snd, seg.next)) return self.emit(self.snd, ack, out);
            const space = receive_window - self.buffered;
            const span = seg.data.len + @as(usize, @intFromBool(seg.flags & fin != 0));
            const overlaps = before(seg.seq, self.rcv) and self.rcv -% seg.seq < span;
            if (seg.seq != self.rcv and seg.seq -% self.rcv >= space and !(overlaps and space != 0))
                return self.emit(self.snd, ack, out);
            fast = self.acknowledge(seg, now);
        }
        if (reply) self.reassemble(if (seg.flags & syn != 0) seg.seq +% 1 else seg.seq, seg);
        if (fast) return self.retransmit(out);
        if (self.fin_pending and !self.outstanding() and self.peer_window != 0) return self.shutdown(now, out);
        return if (reply) self.emit(self.snd, ack, out) else 0;
    }
};

const t = std.testing;

fn testClient(buffers: *Buffers) Client {
    return .{ .port = 80, .local = 50123, .buffers = buffers };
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

test "TCP orders overlapping data, clips duplicates and handles peer-first close" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var out: [1480]u8 = undefined;
    var peer: [1480]u8 = undefined;
    try handshake(&c, &peer, &out);
    _ = header(&peer, 80, 50123, c.rcv +% 2, c.snd, ack, 4096);
    @memcpy(peer[20..24], "cdxy");
    try t.expectEqual(20, c.receive(peer[0..24], 20, &out));
    try t.expectEqual(0, c.buffered);
    put32(peer[4..], c.rcv);
    @memcpy(peer[20..24], "abcd");
    _ = c.receive(peer[0..24], 21, &out);
    _ = c.receive(peer[0..24], 22, &out);
    try t.expectEqual(6, c.buffered);
    put32(peer[4..], 0xffffffff);
    @memcpy(peer[20..24], "cdef");
    peer[13] |= fin;
    _ = c.receive(peer[0..24], 23, &out);
    try t.expectEqualStrings("abcdxy", c.readable());
    try t.expect(c.peer_fin and !c.complete());
    _ = c.consume(3, &out);
    try t.expectEqualStrings("dxy", c.readable());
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

test "paired streams recover a lost first segment from three duplicate ACKs across wrap" {
    var storage: [2]Buffers = undefined;
    var a = testClient(&storage[0]);
    var b = Client{ .local = a.port, .port = a.local, .buffers = &storage[1] };
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    const syn_len = a.open(0xfffffe00, 0, &tx);
    const answer_len = b.answer(Opening.parse(tx[0..syn_len]).?, 14, 1, &rx);
    const ack_len = a.receive(rx[0..answer_len], 2, &tx);
    _ = b.receive(tx[0..ack_len], 3, &rx);
    var data: [4 * max_segment]u8 = undefined;
    for (&data, 0..) |*d, i| d.* = @intCast(i % 251);
    var packets: [4][1480]u8 = undefined;
    for (&packets, 0..) |*packet, i| {
        try t.expectEqual(1480, a.write(data[i * max_segment ..][0..max_segment], 10 + i, packet));
        try t.expectEqual(1_000_010, a.deadline);
    }
    try t.expectEqual(0, a.writable());
    try t.expectEqual(data.len, a.peak_flight);
    for ([_]usize{ 3, 1, 2 }, 0..) |index, i| {
        try t.expectEqual(20, b.receive(&packets[index], 20 + i, &rx));
        try t.expectEqual(0, b.buffered);
        try t.expectEqual(a.una, get32(rx[8..]));
        const len = a.receive(rx[0..20], 30 + i, &tx);
        try t.expectEqual(if (i == 2) @as(usize, 1480) else 0, len);
    }
    try t.expectEqualSlices(u8, &packets[0], &tx);
    try t.expectEqual(1, a.retransmits);
    try t.expectEqual(3, b.reordered);
    try t.expectEqual(20, b.receive(&tx, 40, &rx));
    _ = a.receive(rx[0..20], 41, &tx);
    try t.expectEqualSlices(u8, &data, b.readable());
    try t.expectEqual(0, b.sparse);
    try t.expectEqual(0, a.srtt);
    try t.expect(a.recovery == null and a.cwnd == 2 * max_segment);
    try t.expectEqual(data.len, a.acked);
    try t.expect(!a.outstanding());
    _ = b.receive(&packets[0], 42, &rx);
    try t.expectEqual(data.len, b.buffered);
}

test "out-of-order FIN, overlaps and consumed prefix survive physical ring wrap" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    c.head = receive_window - 3;
    const base = c.rcv;
    _ = header(&rx, c.port, c.local, base +% 5, c.snd, ack | fin, 512);
    @memcpy(rx[20..23], "fgh");
    _ = c.receive(rx[0..23], 20, &tx);
    try t.expect(!c.peer_fin and c.sparse == 3 and c.buffered == 0);
    _ = header(&rx, c.port, c.local, base, c.snd, ack, 512);
    @memcpy(rx[20..22], "ab");
    _ = c.receive(rx[0..22], 21, &tx);
    try t.expectEqualStrings("ab", c.readable());
    _ = c.consume(2, &tx);
    put32(rx[4..], base +% 1);
    @memcpy(rx[20..29], "XcdeXXXXX");
    _ = c.receive(rx[0..29], 22, &tx);
    try t.expectEqual(base +% 9, get32(tx[8..]));
    try t.expect(c.peer_fin and c.sparse == 0);
    try t.expectEqualStrings("c", c.readable());
    _ = c.consume(1, &tx);
    try t.expectEqualStrings("defgh", c.readable());
    try t.expectEqual(8, c.received);
}

test "window changes, stale ACKs and zero-window probes preserve send credit and deferred FIN" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    _ = c.write("1234", 20, &tx);
    _ = header(&rx, c.port, c.local, c.rcv, c.una, ack, 5);
    _ = c.receive(rx[0..20], 30, &tx);
    try t.expectEqual(1, c.writable());
    put16(rx[14..], 0);
    put32(rx[8..], c.snd);
    _ = c.receive(rx[0..20], 40, &tx);
    try t.expectEqual(0, c.writable());
    put16(rx[14..], 4096);
    put32(rx[8..], c.snd -% 1);
    _ = c.receive(rx[0..20], 41, &tx);
    try t.expectEqual(0, c.writable());
    try t.expectEqual(0, c.shutdown(42, &tx));
    try t.expectEqual(0, c.tick(c.deadline - 1, &tx));
    try t.expectEqual(20, c.tick(c.deadline, &tx));
    try t.expectEqual(c.snd -% 1, get32(tx[4..]));
    try t.expect(c.fin_pending and c.probes == 1 and c.failed == null);
    put32(rx[8..], c.snd);
    try t.expectEqual(20, c.receive(rx[0..20], c.deadline, &tx));
    try t.expect(c.sent_fin and !c.fin_pending and tx[13] == fin | ack);
}

test "RTT samples, partial ACKs and loss backoff time only the oldest missing bytes" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    _ = c.write("measured", 100, &tx);
    _ = header(&rx, c.port, c.local, c.rcv, c.snd, ack, 65535);
    _ = c.receive(rx[0..20], 100_100, &tx);
    try t.expectEqual(100_000, c.srtt);
    try t.expectEqual(300_000, c.rto);
    try t.expectEqual(4 * max_segment + 8, c.cwnd);
    _ = c.write("first", 110_000, &tx);
    _ = c.write("second", 120_000, &tx);
    put32(rx[8..], c.una +% 2);
    _ = c.receive(rx[0..20], 130_000, &tx);
    try t.expectEqual(0, c.tick(429_999, &tx));
    try t.expectEqual(29, c.tick(430_000, &tx));
    try t.expectEqualStrings("rstsecond", tx[20..29]);
    try t.expectEqual(600_000, c.rto);
    try t.expectEqual(max_segment, c.cwnd);
    put32(rx[8..], c.snd);
    _ = c.receive(rx[0..20], 430_100, &tx);
    try t.expectEqual(100_000, c.srtt);
    _ = c.write("clean", 440_000, &tx);
    put32(rx[8..], c.snd);
    _ = c.receive(rx[0..20], 460_000, &tx);
    try t.expectEqual(90_000, c.srtt);
    try t.expectEqual(320_000, c.rto);
    try t.expectEqual(24, c.acked);
}

test "sparse data clips at the advertised edge and shutdown never overwrites a pinned read" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    _ = header(&rx, c.port, c.local, c.rcv, c.snd, ack, 100);
    @memcpy(rx[20..24], "keep");
    _ = c.receive(rx[0..24], 20, &tx);
    const pinned = c.readable();
    put32(rx[4..], c.rcv +% (receive_window - 5));
    rx[13] |= fin;
    _ = c.receive(rx[0..24], 21, &tx);
    try t.expect(c.sparse == 1 and c.fin_seq == null);
    _ = c.shutdownRead(&tx);
    for (0..12) |i| {
        _ = header(&rx, c.port, c.local, c.rcv, c.snd, ack, 100);
        @memset(rx[20..1044], 0x55);
        _ = c.receive(rx[0..1044], 22 + i, &tx);
    }
    try t.expect(c.buffered == 0 and c.sparse == 0);
    try t.expectEqualStrings("keep", pinned);
}

test "partial recovery retransmits the second hole and grows by one MSS per window" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    _ = header(&rx, c.port, c.local, c.rcv, c.una, ack, 65535);
    _ = c.receive(rx[0..20], 20, &tx);
    for (0..4) |i| {
        @memset(rx[20..], @intCast(i));
        _ = c.write(rx[20..], 30 + i, &tx);
    }
    for (0..3) |i| _ = c.receive(rx[0..20], 40 + i, &tx);
    try t.expectEqual(1, c.retransmits);
    put32(rx[8..], c.una +% (2 * max_segment));
    try t.expectEqual(1480, c.receive(rx[0..20], 50, &tx));
    try t.expectEqual(c.una, get32(tx[4..]));
    try t.expect(mem.allEqual(u8, tx[20..], 2));
    put32(rx[8..], c.snd);
    _ = c.receive(rx[0..20], 60, &tx);
    try t.expectEqual(2 * max_segment, c.cwnd);
    for (0..2) |i| {
        _ = c.write(rx[20..], 70 + i * 2, &tx);
        put32(rx[8..], c.snd);
        _ = c.receive(rx[0..20], 71 + i * 2, &tx);
        try t.expectEqual((2 + i) * max_segment, c.cwnd);
    }
}

test "a burst lost in full needs only one timer expiry and RTT sampling resumes under load" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    try handshake(&c, &rx, &tx);
    _ = header(&rx, c.port, c.local, c.rcv, c.una, ack, 65535);
    _ = c.receive(rx[0..20], 11, &tx);
    const base = c.una;
    for (0..4) |i| {
        @memset(rx[20..], @intCast(i));
        _ = c.write(rx[20..], 20 + i, &tx);
    }
    try t.expectEqual(1480, c.tick(1_000_020, &tx));
    for (0..4) |i| {
        const seq = base +% @as(u32, @intCast(i * max_segment));
        try t.expectEqual(seq, get32(tx[4..]));
        try t.expect(mem.allEqual(u8, tx[20..], @intCast(i)));
        put32(rx[8..], seq +% max_segment);
        const n = c.receive(rx[0..20], 1_000_030 + i, &tx);
        if (i == 2) {
            var later: [1480]u8 = undefined;
            _ = c.write("more", 1_000_032, &later);
        }
        try t.expectEqual(if (i == 3) @as(usize, 0) else 1480, n);
    }
    try t.expect(c.outstanding() and c.srtt == 0 and c.timeout_end == null);
    try t.expectEqual(4, c.retransmits);
    _ = c.write("clean", 1_000_040, &tx);
    put32(rx[8..], c.snd);
    _ = c.receive(rx[0..20], 1_100_040, &tx);
    try t.expectEqual(100_000, c.srtt);
    try t.expectEqual(4 * max_segment + 9, c.acked);
}

test "readiness ignores duplicate ACKs and gaps until a stream can progress" {
    var buffers: Buffers = undefined;
    var c = testClient(&buffers);
    var tx: [1480]u8 = undefined;
    var rx: [1480]u8 = undefined;
    const opening = c.progress();
    try handshake(&c, &rx, &tx);
    const ready = c.progress();
    try t.expect(!std.mem.eql(u32, &opening, &ready));
    _ = header(&rx, c.port, c.local, c.rcv +% 1, c.una, ack, c.peer_window);
    rx[20] = 'y';
    _ = c.receive(rx[0..21], 30, &tx);
    try t.expectEqual(ready, c.progress());
    _ = c.receive(rx[0..21], 31, &tx);
    try t.expectEqual(ready, c.progress());
    put32(rx[4..], c.rcv);
    rx[20] = 'x';
    _ = c.receive(rx[0..21], 32, &tx);
    try t.expect(!std.mem.eql(u32, &ready, &c.progress()));
    try t.expectEqualStrings("xy", c.readable());
    _ = header(&rx, c.port, c.local, c.rcv, c.una, ack, 0);
    _ = c.receive(rx[0..20], 33, &tx);
    try t.expectEqual(0, c.writable());
    const stalled = c.progress();
    put16(rx[14..], 4096);
    _ = c.receive(rx[0..20], 34, &tx);
    try t.expect(c.writable() > 0);
    try t.expect(!std.mem.eql(u32, &stalled, &c.progress()));
}

test "IPv6 segment limits apply to SYN retries and peers omitting their MSS" {
    var buffers: Buffers = undefined;
    var client = Client{ .port = 443, .local = 4000, .buffers = &buffers };
    client.setMss(1340, 1220);
    try t.expectEqual(1220, client.peer_mss);
    var packet: [1500]u8 = undefined;
    try t.expectEqual(24, client.open(90, 1, &packet));
    try t.expectEqual(1340, get16(packet[22..]));
    try t.expectEqual(24, client.tick(client.deadline, &packet));
    try t.expectEqual(1340, get16(packet[22..]));
    client.negotiate(0);
    try t.expectEqual(1220, client.peer_mss);
    client.negotiate(1460);
    try t.expectEqual(1340, client.peer_mss);
    client.setMss(1220, 1220);
    try t.expectEqual(1220, client.peer_mss);
    client.negotiate(800);
    try t.expectEqual(800, client.peer_mss);
}
