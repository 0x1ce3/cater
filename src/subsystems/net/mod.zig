//! Layer 3 network service. The BSP publishes loopback and optional Ethernet.
//! The IRQ top half only acknowledges and signals a rank-4 wait queue.
//! Thread context serializes protocol state and DMA rings under a mutex.

const io_wait = @import("../../ke/sync/io_wait.zig");
const std = @import("std");
const native = @import("../../abi/native.zig");
const posix = @import("../../abi/posix.zig");
const net = @import("../../drivers/net/device.zig");
const log = @import("../../ke/log.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const time = @import("../../ke/time.zig");
const Mutex = @import("../../ke/sync/mutex.zig").Mutex;
const IrqSpinLock = @import("../../ke/sync/spinlock.zig").IrqSpinLock;
const WaitQueue = @import("../../ke/sync/wait_queue.zig").WaitQueue;
const Stack = @import("ipv4.zig").Stack;
const Stack6 = @import("ipv6.zig").Stack;
const Address6 = @import("../../abi/ipv6.zig").Address;
const tcp = @import("tcp.zig");
const streams = @import("tcp_table.zig");
const TcpFlow = streams.Flow;
/// A bound TCP socket. Only the interface mutex may mutate its queues.
pub const TcpListener = streams.Listener;
const udp = @import("udp.zig");
const ObjectHeader = @import("../../ob/object.zig").ObjectHeader;

// Link protocols borrow these tables. A single lock serializes wildcard
// admission and protects the selected route through packet submission.
const Network = struct {
    lock: Mutex = .{},
    udp4: udp.Table = .{ .notify = io_wait.notify },
    udp6: @import("udp6.zig").Table = .{ .notify = io_wait.notify },
    tcp4: streams.Table = .{ .allocate = Interface.incoming, .notify = io_wait.notify },
    tcp6: streams.Table = .{ .allocate = Interface.incoming, .notify = io_wait.notify },
};

var primary = std.atomic.Value(?*Interface).init(null);
/// Default datagram and probe timeout in microseconds.
pub const timeout_us = 1_000_000;

/// One physical link, its local route and both protocol stacks.
pub const Interface = struct {
    device: ?net.Device,
    allocator: std.mem.Allocator,
    stack: Stack,
    stack6: Stack6,
    lock: *Mutex,
    rx: net.Frame = undefined,
    tx: net.Frame = undefined,
    received: u64 = 0,
    sent: u64 = 0,
    failed: bool = false,

    event_lock: IrqSpinLock = IrqSpinLock.init(.ipc_channel),
    waiters: WaitQueue = .{},
    pending: bool = false,
    interrupts: std.atomic.Value(u64) = .init(0),

    fn signal(self: *Interface) void {
        const guard = self.event_lock.lock();
        self.pending = true;
        _ = self.waiters.wakeOne();
        self.event_lock.unlock(guard);
    }

    fn waitForWork(self: *Interface) void {
        while (true) {
            const guard = self.event_lock.lock();
            if (self.pending) {
                self.pending = false;
                self.event_lock.unlock(guard);
                return;
            }
            self.waiters.sleepLocked(&self.event_lock, guard);
        }
    }

    /// Subscribe under the predicate lock. No spinlock crosses the mutex
    /// release or reacquisition, and a notification in between stays latched.
    pub fn waitUntil(self: *Interface, key: *const anyopaque, deadline: u64) error{Interrupted}!void {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(key);
        self.lock.unlock();
        const result = waiter.waitInterruptible(deadline);
        waiter.cancel();
        self.lock.lock();
        return result;
    }

    fn fail(self: *Interface) void {
        if (!self.failed) {
            self.failed = true;
            self.stack.wakeAll();
            self.stack6.wakeAll();
        }
    }

    /// Dispatch host-local replies before handing a frame to Ethernet.
    pub fn transmit(self: *Interface, len: usize) net.Error!void {
        if (len == 0) return;
        const ipv6 = len >= 14 and std.mem.readInt(u16, self.tx[12..14], .big) == 0x86dd;
        if (ipv6) {
            if (self.stack6.dispatchLocal(&self.tx, len, &self.rx, time.uptimeUs())) return;
        } else if (self.stack.dispatchLocal(&self.tx, len, &self.rx, time.uptimeUs())) return;
        const device = self.device orelse return error.IoError;
        errdefer self.fail();
        try device.send(self.tx[0..len]);
        if (ipv6) self.stack6.config.info.tx +%= 1;
        self.sent +%= 1;
    }

    fn drain(self: *Interface) net.Error!bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.failed) return error.IoError;
        errdefer self.fail();
        // Bound each pass so other CPUs can still query or use the interface.
        for (0..16) |_| {
            const n = try self.device.?.receive(&self.rx) orelse return false;
            self.received +%= 1;
            const len = if (n >= 14 and std.mem.readInt(u16, self.rx[12..14], .big) == 0x86dd)
                self.stack6.receive(self.rx[0..n], time.uptimeUs(), &self.tx)
            else
                self.stack.receive(self.rx[0..n], time.uptimeUs(), &self.tx);
            if (len > 0) try self.transmit(len);
        }
        return true;
    }

    fn sendTcp(self: *Interface, flow: *const TcpFlow, size: usize) net.Error!void {
        if (size == 0) return;
        const len = switch (flow.target) {
            .v4 => self.stack.wrapTcp(flow, size, &self.tx),
            .v6 => self.stack6.wrapTcp(flow, size, &self.tx),
        };
        try self.transmit(len);
    }

    fn connections(self: *Interface, target: streams.Ip) *streams.Table {
        return if (target == .v6) self.stack6.connections else self.stack.connections;
    }

    fn newStream(self: *Interface, target: streams.Ip, port: u16, local: u16) !*TcpStream {
        const stream = try self.allocator.create(TcpStream);
        stream.iface = self;
        stream.flow = .{ .target = target, .source = target.any(), .client = .{ .port = port, .local = local, .buffers = &stream.buffers } };
        stream.reading = false;
        stream.error_reported = false;
        stream.writing = false;
        stream.retire_at = 0;
        return stream;
    }

    fn incoming(table: *streams.Table, target: streams.Ip, request: tcp.Opening) ?*TcpFlow {
        _ = table;
        const iface = primary.load(.acquire) orelse return null;
        const stream = iface.newStream(target, request.remote, request.local) catch return null;
        return &stream.flow;
    }

    // Final handle release can happen under a spinlock. Only this thread or
    // a new connect, under the interface mutex, may retire the backing store.
    fn serviceTcp(self: *Interface, now: u64) net.Error!void {
        try self.serviceTable(self.stack.connections, now);
        try self.serviceTable(self.stack6.connections, now);
    }

    fn serviceTable(self: *Interface, table: *streams.Table, now: u64) net.Error!void {
        for (&table.flows) |*slot| {
            const flow = slot.* orelse continue;
            try self.serviceFlow(flow, now);
        }
        for (&table.bindings) |*slot| {
            const server = slot.* orelse continue;
            if (server.dropped.load(.acquire) and server.pending == 0) {
                slot.* = null;
                self.allocator.destroy(server);
            }
        }
    }

    fn serviceFlow(self: *Interface, flow: *TcpFlow, now: u64) net.Error!void {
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

    fn protocolTimer(arg: usize) void {
        const self: *Interface = @ptrFromInt(arg);
        var next_check = time.uptimeUs() + timeout_us;
        while (true) {
            self.lock.lock();
            const now = time.uptimeUs();
            const len = if (self.device != null) self.stack.tick(now, &self.tx) else 0;
            if (!self.failed and len > 0) self.transmit(len) catch {
                log.err(.net, "DHCP transmission failed", .{});
            };
            // Drain a bounded batch to keep query responses timely when
            // several sockets have joined the same link at once.
            if (!self.failed and self.device != null) {
                for (0..8) |_| {
                    const size = self.stack6.tick(now, &self.tx);
                    if (size == 0) break;
                    self.transmit(size) catch break;
                }
                for (0..8) |_| {
                    const size = self.stack.membershipFrame(now, &self.tx);
                    if (size == 0) break;
                    self.transmit(size) catch break;
                }
            }
            self.serviceTcp(time.uptimeUs()) catch {
                log.err(.net, "TCP transmission failed", .{});
            };
            // Keep servicing deferred frees after a device failure.
            self.stack.ports.reap(self.allocator);
            self.stack6.ports.reap(self.allocator);
            const stop = self.failed and self.stack.connections.empty() and self.stack6.connections.empty() and self.stack.ports.empty() and self.stack6.ports.empty();
            // A missed initial RX notification can leave a level-triggered
            // device asserted through multiple DHCP retries. Re-arm it and
            // request one ring drain without inflating the IRQ statistics.
            const check_rx = self.device != null and !self.failed and self.stack.address == 0 and now >= next_check;
            if (check_rx) {
                self.device.?.acknowledge();
                next_check = now + timeout_us;
            }
            self.lock.unlock();
            if (check_rx) self.signal();
            if (stop) return;
            scheduler.sleepMs(50);
        }
    }

    fn worker(arg: usize) void {
        const self: *Interface = @ptrFromInt(arg);
        // An AP may run this worker immediately after spawn. Do not start
        // DHCP until the BSP has published the interface and enabled its IRQ.
        self.waitForWork();
        _ = scheduler.spawn("net-timer", protocolTimer, arg, 0) catch {
            self.lock.lock();
            self.fail();
            self.lock.unlock();
            log.err(.net, "Cannot start network timer", .{});
            return;
        };
        while (true) {
            while (self.drain() catch {
                log.err(.net, "Stopped processing packets after a device failure", .{});
                return;
            }) scheduler.yield();
            self.waitForWork();
        }
    }
};

/// Publish loopback even without a NIC. Only Ethernet needs an IRQ worker
/// and DHCP. Both configurations use the timer for deferred socket release.
pub fn start(device: ?net.Device, allocator: std.mem.Allocator, controller: @import("../../drivers/irq/controller.zig").IrqController, hart_id: u32) !void {
    const network = try allocator.create(Network);
    errdefer allocator.destroy(network);
    network.* = .{};
    const iface = try allocator.create(Interface);
    errdefer allocator.destroy(iface);
    const mac: net.Mac = if (device) |nic| nic.mac else @splat(0);
    iface.* = .{
        .device = device,
        .allocator = allocator,
        .lock = &network.lock,
        .stack = .{ .mac = mac, .ports = &network.udp4, .connections = &network.tcp4, .client_state = .{ .xid = std.mem.readInt(u32, mac[2..6], .big) } },
        .stack6 = .{ .ports = &network.udp6, .connections = &network.tcp6 },
    };
    iface.stack6.config.start(mac, time.uptimeUs());
    const arg = @intFromPtr(iface);
    if (device) |nic| {
        _ = try scheduler.spawn("net-rx", Interface.worker, arg, 0);
        primary.store(iface, .release);
        controller.enableIrq(hart_id, nic.irq, 1);
        iface.signal();
        log.info(.net, "eth0 up, requesting an IPv4 lease", .{});
    } else {
        _ = try scheduler.spawn("net-timer", Interface.protocolTimer, arg, 0);
        primary.store(iface, .release);
    }
    log.info(.net, "lo up, 127.0.0.1/8 and ::1/128", .{});
}

/// Signals the worker once for any number of completions before it runs.
pub fn handleIrq(irq: u32) bool {
    const iface = primary.load(.acquire) orelse return false;
    const device = iface.device orelse return false;
    if (irq != device.irq) return false;
    device.acknowledge();
    _ = iface.interrupts.fetchAdd(1, .monotonic);
    iface.signal();
    return true;
}

/// Returns a consistent copy of the interface configuration and counters.
pub fn snapshot() error{ NoDevice, IoError }!native.NetConfig {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    const device = iface.device orelse return error.NoDevice;
    const lease = iface.stack.client_state.lease;
    return .{
        .dns = if (lease) |l| l.dns else 0,
        .lease_seconds = if (lease) |l| @intCast(((l.expires -| time.uptimeUs()) + 999999) / 1_000_000) else 0,
        .info = .{
            .mac = device.mac,
            .address = iface.stack.address,
            .gateway = iface.stack.gateway,
            .prefix_len = @popCount(iface.stack.mask),
            .rx_frames = iface.received,
            .tx_frames = iface.sent,
            .interrupts = iface.interrupts.load(.monotonic),
        },
    };
}

/// Copy loopback counters without requiring a device or a DHCP lease.
pub fn loopbackInfo() error{NoDevice}!native.LoopbackInfo {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack.loopback;
}

/// Return a coherent count of link traffic and local group deliveries.
pub fn groupStats() error{NoDevice}!native.GroupStats {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack.group_stats;
}

/// Include pre-bind subscriptions but never expose endpoint storage.
pub fn udpGroups(records: []native.GroupInfo) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    var count: usize = 0;
    for (iface.stack.ports.slots) |slot| {
        const ep = slot orelse continue;
        if (ep.dropped.load(.acquire)) continue;
        if (count == records.len) break;
        records[count] = .{
            .local_address = ep.local.ip,
            .local_port = ep.local.port,
            .multicast_ttl = ep.settings.ttl,
            .count = @intCast(ep.memberships.count),
            .output_address = ep.settings.output.address,
            .output_index = ep.settings.output.index,
            .broadcast = @intFromBool(ep.settings.broadcast_allowed),
            .reuse = @intFromBool(ep.settings.reuse),
            .loop = @intFromBool(ep.settings.loop),
            .all = @intFromBool(ep.settings.all),
            .memberships = ep.memberships.list,
        };
        count += 1;
    }
    return count;
}

/// Takes a coherent transport snapshot without exposing a live queue.
pub fn endpoints(records: []native.EndpointInfo) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack.endpoints(records);
}

/// Copy TCP counters under the same lock as sequence and window updates.
pub fn tcpStats(records: []native.TcpStats) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack.tcpStats(records);
}

const ExchangeError = error{ NoDevice, ConnectionRefused, IoError, Busy, InvalidAddress, InvalidSize, TimedOut, WouldBlock, Interrupted };

/// Runs a bounded ARP/ICMP exchange and reports wire time after ARP.
pub fn ping(target: u32) ExchangeError!u64 {
    return exchange(target, 0, &.{}, 0);
}

/// The caller owns the bounce buffer throughout the synchronous exchange.
pub fn udpExchange(target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!usize {
    if (port == 0 or size > buffer.len) return error.InvalidSize;
    return @intCast(try exchange(target, port, buffer, size));
}

// The worker timestamps replies independently of the calling CPU's tick.
// The pending slot stays reserved while the caller sleeps without locks.
fn exchange(target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!u64 {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    if (iface.stack.address == 0 and !iface.stack.isLocal(target)) return error.WouldBlock;
    const start_us = time.uptimeUs();
    const len = if (port == 0)
        try iface.stack.begin(target, start_us, &iface.tx)
    else
        try iface.stack.beginUdp(target, port, buffer[0..size], start_us, &iface.tx);
    defer iface.stack.finish();
    try iface.transmit(len);
    while (true) {
        if (iface.failed) return error.IoError;
        const probe = iface.stack.pending.?;
        if (probe.refused) return error.ConnectionRefused;
        if (probe.invalidated) return error.WouldBlock;
        if (probe.rtt_us) |us| {
            if (port == 0) return us;
            if (probe.size > buffer.len) return error.InvalidSize;
            @memcpy(buffer[0..probe.size], iface.stack.payload[0..probe.size]);
            return probe.size;
        }
        if (time.uptimeUs() -| start_us >= timeout_us) return error.TimedOut;
        try iface.waitUntil(&iface.stack.pending, start_us +| timeout_us);
    }
}

/// Copy IPv6 addresses, router and protocol counters atomically.
pub fn ipv6Info() error{NoDevice}!native.Ipv6Info {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.snapshot();
}

/// Copy only live IPv6 neighbors, clipped to the caller's capacity.
pub fn neighbors6(records: []native.Neighbor6) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.config.cache.snapshot(records);
}

/// Copy IPv6 datagram endpoints without exposing the table or its lock.
pub fn udp6Info(records: []native.Udp6Info) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.endpoints(records);
}

/// Bound resolution separately from the echo reply timeout. A request
/// reserves the ICMPv6 slot only after a neighbor is available.
pub fn ping6(dest: Address6, scope: u32) !u64 {
    const iface = try lockInterface();
    defer iface.lock.unlock();
    const stack = &iface.stack6;
    const until = time.uptimeUs() +| 4 * timeout_us;
    while (true) {
        const now = time.uptimeUs();
        if (iface.failed) return error.IoError;
        if (now >= until) return error.TimedOut;
        const send = try stack.beginEcho(dest, scope, now, &iface.tx);
        switch (send) {
            .packet => |size| {
                defer stack.ping = null;
                try iface.transmit(size);
                const deadline = now +| timeout_us;
                while (stack.ping.?.elapsed == null) {
                    if (iface.failed) return error.IoError;
                    if (time.uptimeUs() >= deadline) return error.TimedOut;
                    try iface.waitUntil(&stack.ping, deadline);
                }
                return stack.ping.?.elapsed.?;
            },
            .pending => try iface.waitUntil(&stack.config.cache, @min(until, now +| 200_000)),
        }
    }
}

/// Snapshot IPv6 TCP handshakes, listeners and connected streams.
pub fn tcp6Info(records: []native.Tcp6Info) error{NoDevice}!usize {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.tcpInfo(records);
}

/// Acquire the primary interface mutex, rejecting offline devices.
pub fn lockInterface() !*Interface {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    if (iface.failed) {
        iface.lock.unlock();
        return error.IoError;
    }
    return iface;
}

/// UDP over IPv4, with the same queue reservations as IPv6.
pub const Datagram = @import("datagram.zig").File(false);
/// UDP over IPv6, including scoped multicast memberships.
pub const Datagram6 = @import("datagram.zig").File(true);

/// Default TCP read timeout, also used for bounded transport waits.
pub const stream_timeout_us = 8_000_000;
const StreamError = tcp.Failure || error{ Interrupted, NoDevice, InvalidAddress, Busy, NoBufferSpace, IoError, OutOfMemory, PeerClosed, NotConnected, AddressNotAvailable, InvalidArgument, AddressInUse };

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

/// Reserves a port and optionally enables passive opens in the same lock scope.
pub fn tcpBind(local: streams.Address, backlog: ?usize) !*TcpListener {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    const now = time.uptimeUs();
    try iface.serviceTcp(now);
    const binding = try iface.allocator.create(TcpListener);
    errdefer iface.allocator.destroy(binding);
    switch (local.ip) {
        .v4 => |ip| try iface.stack.bindTcp(binding, .{ .ip = ip, .port = local.port }, now),
        .v6 => try iface.stack6.bindTcp(binding, local, now),
    }
    if (backlog) |limit| binding.listen(limit);
    return binding;
}

/// Enables or resizes a listener without dropping previously queued peers.
pub fn tcpListen(binding: *TcpListener, backlog: usize) !void {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    binding.listen(backlog);
}

/// Reads the listener state under the same mutex as backlog changes.
pub fn isListening(binding: *TcpListener) bool {
    const iface = primary.load(.acquire) orelse return false;
    iface.lock.lock();
    defer iface.lock.unlock();
    return binding.backlog != 0;
}

/// A listener becomes readable only when accept can take a live connection.
pub fn pollBinding(binding: *TcpListener, waiter: ?*io_wait.Waiter) u16 {
    if (waiter) |w| w.watch(binding);
    const iface = primary.load(.acquire) orelse return posix.POLLERR;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return posix.POLLERR;
    if (binding.backlog == 0) return posix.POLLHUP;
    for (binding.ready[0..binding.count]) |flow| {
        if (flow.client.failed == null) return posix.POLLIN;
    }
    return 0;
}

/// Accepts in handshake completion order. The caller pins the listening file
/// across waits. Timeout and copy failures must not publish a partial file.
pub fn tcpAccept(binding: *TcpListener, wait_us: u64, dont_wait: bool) !*TcpStream {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (binding.backlog == 0) return error.InvalidArgument;
    const start_us = time.uptimeUs();
    while (true) {
        if (iface.failed) return error.IoError;
        if (binding.count != 0) {
            const flow = binding.ready[0];
            if (flow.client.failed != null) {
                try iface.serviceFlow(flow, time.uptimeUs());
                continue;
            }
            const stream: *TcpStream = @fieldParentPtr("flow", flow);
            binding.unlink(flow);
            stream.header = ObjectHeader.init(.tcp_stream, &.{ .destroy = TcpStream.destroy });
            return stream;
        }
        if (dont_wait or (wait_us != 0 and time.uptimeUs() -| start_us >= wait_us)) return error.WouldBlock;
        try iface.waitUntil(binding, if (wait_us == 0) std.math.maxInt(u64) else start_us +| wait_us);
    }
}

/// Opens one active stream and transfers its initial reference to the caller.
pub fn tcpConnect(target: u32, port: u16) StreamError!*TcpStream {
    return tcpConnectBound(.{ .v4 = target }, port, null, false);
}

/// Uses an optional explicit local port while preserving the reservation on failure.
pub fn tcpConnectBound(target: streams.Ip, port: u16, binding: ?*TcpListener, dont_wait: bool) StreamError!*TcpStream {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    if (target == .v4 and iface.stack.address == 0 and !iface.stack.isLocal(target.v4)) return error.WouldBlock;
    try iface.serviceTcp(time.uptimeUs());
    const table = iface.connections(target);
    if (table.count() == native.tcp_capacity) return error.NoBufferSpace;
    if (binding) |bound| {
        if (bound.backlog != 0) return error.InvalidArgument;
    }
    const stream = try iface.newStream(target, port, if (binding) |bound| bound.local.port else 0);
    errdefer iface.allocator.destroy(stream);
    if (binding) |bound| stream.flow.source = bound.local.ip;
    const len = switch (target) {
        .v4 => try iface.stack.beginTcp(&stream.flow, time.uptimeUs(), &iface.tx),
        .v6 => try iface.stack6.beginTcp(&stream.flow, time.uptimeUs(), &iface.tx),
    };
    errdefer table.detach(&stream.flow, time.uptimeUs());
    try iface.transmit(len);
    const deadline = time.uptimeUs() + stream_timeout_us + 2_000_000;
    if (!dont_wait) {
        // A local RST or a complete handshake can arrive during transmit.
        try stream.check();
        while (!stream.flow.client.connected) try stream.pause(deadline);
    }
    stream.header = ObjectHeader.init(.tcp_stream, &.{ .destroy = TcpStream.destroy });
    return stream;
}
