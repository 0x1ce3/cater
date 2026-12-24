//! Layer 3 TCP stream I/O. The interface mutex serializes flow state.
//! Reader and writer reservations survive dropping that mutex for user copies.

const io_wait = @import("../../core/sync/io_wait.zig");
const std = @import("std");
const posix = @import("cater_abi").posix;
const time = @import("../../core/time.zig");
const tcp = @import("mod.zig");
const streams = @import("table.zig");
const TcpFlow = streams.Flow;
const ObjectHeader = @import("../../objects/object.zig").ObjectHeader;
const interfaces = @import("../interface.zig");
const Interface = interfaces.Interface;
const net = @import("../../drivers/net/device.zig");
const links = @import("cater_abi").net_link;

/// Default TCP read timeout, also used for bounded transport waits.
pub const stream_timeout_us = 8_000_000;
/// Failures propagated by a connected stream or a pending active open.
pub const StreamError = tcp.Failure || error{ Interrupted, NoDevice, InvalidAddress, Busy, NoBufferSpace, IoError, OutOfMemory, PeerClosed, NotConnected, AddressNotAvailable, InvalidArgument, AddressInUse };

/// One retained capability identifies one active connection. Protocol state
/// and the reader/writer reservations live under the interface mutex.
pub const TcpStream = struct {
    header: ObjectHeader,
    iface: *Interface,
    flow: TcpFlow,
    buffers: tcp.Buffers,
    reading: bool,
    writing: bool,
    error_reported: bool,
    retire_at: u64,

    /// Publish the object only after successful accept or connection setup.
    pub fn initHeader(self: *TcpStream) void {
        self.header = ObjectHeader.init(.tcp_stream, &.{ .destroy = destroy });
    }

    /// Called under the interface mutex. A local peer may have replied during transmit.
    pub fn waitConnected(self: *TcpStream, deadline: u64) StreamError!void {
        try self.check();
        while (!self.flow.client.connected) try self.pause(deadline);
    }

    fn destroy(header: *ObjectHeader) void {
        const self: *TcpStream = @fieldParentPtr("header", header);
        // No access after publication. The timer can reclaim us immediately.
        self.flow.dropped.store(true, .release);
    }

    fn check(self: *const TcpStream) StreamError!void {
        if (self.iface.failed) return error.IoError;
        if (self.flow.client.failed) |err| return err;
    }

    /// Snapshot active-open completion without exposing the mutable flow.
    pub fn established(self: *TcpStream) bool {
        self.iface.lock.lock();
        defer self.iface.lock.unlock();
        return self.flow.client.connected;
    }

    /// SO_ERROR is consumed once across aliases. Transport failures remain
    /// terminal for data transfers even after their notification is consumed.
    pub fn takeError(self: *TcpStream) ?StreamError {
        self.iface.lock.lock();
        defer self.iface.lock.unlock();
        if (self.error_reported) return null;
        self.check() catch |err| {
            self.error_reported = true;
            return err;
        };
        return null;
    }

    /// Undo an SO_ERROR reservation if the caller's output buffer faulted.
    pub fn restoreError(self: *TcpStream) void {
        self.iface.lock.lock();
        defer self.iface.lock.unlock();
        self.error_reported = false;
        io_wait.notify(&self.flow);
    }

    /// Observe only transitions that can make a nonblocking operation progress.
    pub fn poll(self: *TcpStream, waiter: ?*io_wait.Waiter) u16 {
        if (waiter) |w| w.watch(&self.flow);
        self.iface.lock.lock();
        defer self.iface.lock.unlock();
        const c = &self.flow.client;
        if (self.iface.failed or c.failed != null) {
            var ready: u16 = posix.POLLHUP | posix.POLLOUT;
            if (!self.error_reported) ready |= posix.POLLERR;
            return ready;
        }
        if (!c.connected) return 0;
        var ready: u16 = 0;
        if (c.peer_fin or c.read_shutdown) ready |= posix.POLLIN | posix.POLLRDHUP;
        if (!self.reading and c.buffered != 0) ready |= posix.POLLIN;
        if (!self.writing and c.writable() != 0) ready |= posix.POLLOUT;
        if ((c.sent_fin or c.fin_pending) and (c.peer_fin or c.read_shutdown)) ready |= posix.POLLHUP;
        return ready;
    }

    fn pause(self: *TcpStream, deadline: u64) StreamError!void {
        if (time.uptimeUs() >= deadline) return error.TimedOut;
        try self.iface.waitUntil(&self.flow, deadline);
        try self.check();
    }

    /// Native writes wait for acknowledgment of a bounded prefix. A null slice
    /// requests an orderly FIN without discarding the receive direction.
    pub fn write(self: *TcpStream, bytes: ?[]const u8) StreamError!usize {
        return self.send(bytes, false, true);
    }

    /// Socket writes can return as soon as the send ring owns the bytes.
    pub fn writeMode(self: *TcpStream, bytes: ?[]const u8, dont_wait: bool) StreamError!usize {
        return self.send(bytes, dont_wait, bytes == null and !dont_wait);
    }

    fn send(self: *TcpStream, bytes: ?[]const u8, dont_wait: bool, wait_ack: bool) StreamError!usize {
        const iface = self.iface;
        iface.lock.lock();
        defer iface.lock.unlock();
        try self.check();
        if (self.writing) return if (dont_wait) error.WouldBlock else error.Busy;
        if (!self.flow.client.connected and bytes == null) return error.NotConnected;
        if (self.flow.client.sent_fin or self.flow.client.fin_pending) return if (bytes == null) 0 else error.PeerClosed;
        // A synchronous send that keeps the interface mutex never exposes
        // the writer reservation. In particular, repeated EAGAIN calls must
        // not wake readers or pollers waiting on this same flow.
        var signal_release = bytes == null or wait_ack;
        self.writing = true;
        defer {
            self.writing = false;
            if (signal_release) io_wait.notifyEvents(&self.flow, posix.POLLOUT);
        }
        var count: usize = 0;
        if (bytes) |data| {
            if (data.len == 0) return 0;
            if (dont_wait and self.flow.client.writable() == 0) return error.WouldBlock;
            const wait_window = time.uptimeUs() + stream_timeout_us;
            while (self.flow.client.writable() == 0) {
                signal_release = true;
                try self.pause(wait_window);
            }
            // Bound mutex hold time even for a peer advertising a tiny MSS.
            for (0..8) |_| {
                const n = @min(data.len - count, self.flow.client.writable());
                if (n == 0) break;
                try iface.sendTcp(&self.flow, self.flow.client.write(data[count..][0..n], time.uptimeUs(), self.flow.segment(&iface.tx)));
                count += n;
            }
        } else {
            try iface.sendTcp(&self.flow, self.flow.client.shutdown(time.uptimeUs(), self.flow.segment(&iface.tx)));
        }
        if (!wait_ack) return count;
        const deadline = time.uptimeUs() + stream_timeout_us;
        while (self.flow.client.outstanding() or self.flow.client.fin_pending) {
            self.pause(deadline) catch |err| {
                // Do not let a retry by userspace duplicate unconfirmed bytes.
                if (err == error.Interrupted and count != 0) return count;
                if (err == error.TimedOut and self.flow.client.failed == null) {
                    try iface.sendTcp(&self.flow, self.flow.client.abort(self.flow.segment(&iface.tx)));
                    self.flow.client.failed = error.TimedOut;
                }
                return err;
            };
        }
        return count;
    }

    /// Make future reads return EOF without closing the write direction.
    pub fn shutdownRead(self: *TcpStream) StreamError!void {
        const iface = self.iface;
        iface.lock.lock();
        defer iface.lock.unlock();
        try self.check();
        if (!self.flow.client.connected) return error.NotConnected;
        try iface.sendTcp(&self.flow, self.flow.client.shutdownRead(self.flow.segment(&iface.tx)));
        io_wait.notify(&self.flow);
    }

    /// The retained handle pins the stream. RX can append while deliver
    /// copies the reserved prefix without the mutex. Faults leave it unread.
    pub fn read(self: *TcpStream, capacity: usize, socket_timeout: ?u64, dont_wait: bool, context: anytype, comptime deliver: anytype) !usize {
        return self.readMode(capacity, socket_timeout, dont_wait, false, context, deliver);
    }

    /// A peek borrows the same stable prefix without granting receive credit.
    pub fn readMode(self: *TcpStream, capacity: usize, socket_timeout: ?u64, dont_wait: bool, peek: bool, context: anytype, comptime deliver: anytype) !usize {
        const iface = self.iface;
        iface.lock.lock();
        defer iface.lock.unlock();
        try self.check();
        if (capacity == 0) return 0;
        if (self.reading) return if (dont_wait) error.WouldBlock else error.Busy;
        self.reading = true;
        defer {
            self.reading = false;
            // A peek or short read has not produced another segment.
            if (self.flow.client.buffered != 0) io_wait.notifyEvents(&self.flow, 0);
        }
        const wait_us = socket_timeout orelse stream_timeout_us;
        const deadline = if (wait_us == 0) std.math.maxInt(u64) else time.uptimeUs() +| wait_us;
        while (self.flow.client.buffered == 0) {
            if (self.flow.client.peer_fin or self.flow.client.read_shutdown) return 0;
            if (dont_wait) return error.WouldBlock;
            self.pause(deadline) catch |err| {
                // An idle POSIX read is retryable. A failed transport keeps
                // its terminal error, including a retransmission timeout.
                if (err == error.TimedOut and socket_timeout != null and self.flow.client.failed == null) return error.WouldBlock;
                return err;
            };
        }
        const data = self.flow.client.readable();
        const count = @min(capacity, data.len);
        {
            iface.lock.unlock();
            defer iface.lock.lock();
            try deliver(context, data[0..count]);
        }
        // SHUT_RD may have discarded the logical queue during usercopy.
        if (peek or self.flow.client.read_shutdown) return count;
        const size = self.flow.client.consume(count, self.flow.segment(&iface.tx));
        // Bytes already reached userspace. A failed window update is visible
        // on the next operation via the interface's permanent failure flag.
        if (!iface.failed) iface.sendTcp(&self.flow, size) catch {};
        return count;
    }
};

/// Allocate stream backing storage before publication.
pub fn newStream(self: *Interface, target: streams.Ip, port: u16, local: u16) !*TcpStream {
    const stream = try self.allocator.create(TcpStream);
    stream.iface = self;
    stream.flow = .{ .target = target, .source = target.any(), .client = .{ .port = port, .local = local, .buffers = &stream.buffers } };
    stream.reading = false;
    stream.error_reported = false;
    stream.writing = false;
    stream.retire_at = 0;
    return stream;
}

/// Allocate an inbound connection under the interface mutex.
pub fn incoming(table: *streams.Table, link: u32, target: streams.Ip, request: tcp.Opening) ?*TcpFlow {
    _ = table;
    const network = interfaces.inventory() orelse return null;
    const iface = network.interfaces[links.slotForIndex(link) orelse return null];
    const stream = newStream(iface, target, request.remote, request.local) catch return null;
    return &stream.flow;
}

// Final handle release can happen under a spinlock. Only this thread or
// a new connect, under the interface mutex, may retire the backing store.
/// Advance both transport tables under the interface mutex.
pub fn serviceTcp(self: *Interface, now: u64) net.Error!void {
    try serviceTable(self, self.stack.connections, now);
    try serviceTable(self, self.stack6.connections, now);
}

fn serviceTable(self: *Interface, table: *streams.Table, now: u64) net.Error!void {
    for (&table.flows) |*slot| {
        const flow = slot.* orelse continue;
        if (flow.link == self.index) try serviceFlow(self, flow, now);
    }
    for (&table.bindings) |*slot| {
        const server = slot.* orelse continue;
        if (server.dropped.load(.acquire) and server.pending == 0) {
            slot.* = null;
            self.allocator.destroy(server);
        }
    }
}

/// Advance a connection and reclaim detached storage when safe.
pub fn serviceFlow(self: *Interface, flow: *TcpFlow, now: u64) net.Error!void {
    const client = &flow.client;
    const stream: *TcpStream = @fieldParentPtr("flow", flow);
    if (flow.listener) |server| {
        // Pending children are owned exclusively by the interface.
        // Only accept transfers ownership to a reference-counted file.
        if (server.dropped.load(.acquire) or client.failed != null or self.failed) {
            if (!self.failed and client.failed == null) try self.sendTcp(flow, client.abort(flow.segment(&self.tx)));
            self.connections(flow.target).detach(flow, now);
            self.allocator.destroy(stream);
            return;
        }
    } else if (flow.dropped.load(.acquire)) {
        // An active open can lose its last fd before neighbor resolution or SYN completes.
        // No FIN is possible until the stream has entered ESTABLISHED.
        if (!client.connected) {
            self.connections(flow.target).detach(flow, now);
            self.allocator.destroy(stream);
            return;
        }
        if (!self.failed and client.failed == null and !client.complete()) {
            if (stream.retire_at == 0) stream.retire_at = now + stream_timeout_us;
            if (now >= stream.retire_at or client.buffered != 0 or client.sparse != 0) {
                try self.sendTcp(flow, client.abort(flow.segment(&self.tx)));
            } else if (!client.sent_fin and !client.fin_pending) {
                try self.sendTcp(flow, client.shutdown(now, flow.segment(&self.tx)));
            }
        }
        if (self.failed or client.failed != null or client.complete()) {
            self.connections(flow.target).detach(flow, now);
            self.allocator.destroy(stream);
            return;
        }
    }
    if (self.failed) return;
    const len = switch (flow.target) {
        .v4 => self.stack.tickTcp(flow, now, &self.tx),
        .v6 => self.stack6.tickTcp(flow, now, &self.tx),
    };
    if (len != 0) try self.transmit(len);
}
