//! Layer 3 network service. The BSP publishes loopback and optional Ethernet.
//! The IRQ top half only acknowledges and signals a rank-4 wait queue.
//! Thread context serializes protocol state and DMA rings under a mutex.

const io_wait = @import("../core/sync/io_wait.zig");
const std = @import("std");
const native = @import("cater_abi").native;
const posix = @import("cater_abi").posix;
const net = @import("../drivers/net/device.zig");
const log = @import("../core/diagnostics/log.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const time = @import("../core/time.zig");
const Mutex = @import("../core/sync/mutex.zig").Mutex;
const IrqSpinLock = @import("../core/sync/spinlock.zig").IrqSpinLock;
const WaitQueue = @import("../core/sync/wait_queue.zig").WaitQueue;
const Stack = @import("ipv4/mod.zig").Stack;
const Address6 = @import("cater_abi").ipv6.Address;
const streams = @import("tcp/table.zig");
/// A bound TCP socket. Only the interface mutex may mutate its queues.
pub const TcpListener = streams.Listener;

const links = @import("cater_abi").net_link;
const routes = @import("route.zig");
const status = @import("status.zig");

const interfaces = @import("interface.zig");
const Network = interfaces.Network;
const first = interfaces.first;
const lockRoute = interfaces.lockRoute;
/// The immutable link identity and mutable protocol stacks.
pub const Interface = interfaces.Interface;
/// Match a link index against the published inventory.
pub const present = interfaces.present;
/// Default query timeout.
pub const timeout_us = interfaces.timeout_us;
/// Acquire the network mutex and borrow the default link.
pub const lockInterface = interfaces.lockInterface;
/// Resolve a route under the network mutex.
pub const selectLocked = interfaces.selectLocked;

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
        stream_api.serviceTcp(self, time.uptimeUs()) catch {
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

fn byMac(_: void, a: net.Device, b: net.Device) bool {
    return std.mem.order(u8, &a.mac, &b.mac) == .lt;
}

fn prepare(network: *Network, device: ?net.Device, allocator: std.mem.Allocator) !void {
    const iface = try allocator.create(Interface);
    errdefer allocator.destroy(iface);
    const mac: net.Mac = if (device) |dev| dev.mac else @splat(0);
    const id = links.indexForSlot(network.count);
    iface.* = .{
        .index = id,
        .device = device,
        .allocator = allocator,
        .lock = &network.lock,
        .stack = .{ .index = id, .mac = mac, .ports = &network.udp4, .connections = &network.tcp4, .client_state = .{ .xid = std.mem.readInt(u32, mac[2..6], .big) } },
        .stack6 = .{ .ports = &network.udp6, .connections = &network.tcp6 },
    };
    iface.stack6.config.index = id;
    iface.stack6.config.start(mac, time.uptimeUs());
    const arg = @intFromPtr(iface);
    if (device != null) {
        _ = try scheduler.spawn("net-rx", worker, arg, 0);
    } else {
        _ = try scheduler.spawn("net-timer", protocolTimer, arg, 0);
    }
    network.interfaces[network.count] = iface;
    network.count += 1;
}

/// Publish the complete boot inventory before enabling reception. The
/// loopback owner also runs on machines without an Ethernet device.
pub fn start(devices: []net.Device, allocator: std.mem.Allocator, controller: ?@import("../drivers/irq/controller.zig").IrqController, hart_id: u32) !void {
    const network = try allocator.create(Network);
    errdefer allocator.destroy(network);
    network.* = .{ .tcp4 = .{ .allocate = stream_api.incoming, .notify = io_wait.notify }, .tcp6 = .{ .allocate = stream_api.incoming, .notify = io_wait.notify } };
    std.sort.insertion(net.Device, devices, {}, byMac);
    for (devices) |device| {
        if (network.count == links.capacity) break;
        prepare(network, device, allocator) catch |err| {
            log.warn(.net, "Skipping Ethernet adapter ({s})", .{@errorName(err)});
        };
    }
    if (network.count == 0) try prepare(network, null, allocator);
    interfaces.publish(network);
    for (network.all(), 0..) |iface, slot| {
        const nic = iface.device orelse continue;
        controller.?.enableIrq(hart_id, nic.irq, 1, .{ .ethernet = @intCast(slot) });
        iface.signal();
        log.info(.net, "{s} up, requesting an IPv4 lease", .{links.name(iface.index).?});
    }
    log.info(.net, "lo up, 127.0.0.1/8 and ::1/128", .{});
}

/// PCI INTx can be shared. Service all matching adapters before completion.
pub fn handleIrq(irq: u32) bool {
    const network = interfaces.inventory() orelse return false;
    var handled = false;
    for (network.all()) |iface| {
        const device = iface.device orelse continue;
        if (device.irq != irq) continue;
        device.acknowledge();
        _ = iface.interrupts.fetchAdd(1, .monotonic);
        iface.signal();
        handled = true;
    }
    return handled;
}

/// Read the default IPv4 configuration for programs predating link selection.
pub fn snapshot() error{ NoDevice, IoError }!native.NetConfig {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    return configFor(iface);
}

/// Preserve the numeric selector across discovery order changes. Reports
/// failed adapters as down, so their counters remain available for diagnosis.
pub fn linkInfo(index: u32) error{NoDevice}!native.LinkInfo {
    const network = interfaces.inventory() orelse return error.NoDevice;
    network.lock.lock();
    defer network.lock.unlock();
    return linkInfoLocked(network, index);
}

/// Capture one generation of addresses, routes, neighbors and counters.
/// Formatting and copying to userspace happen after releasing the mutex.
pub fn snapshotLinks(out: *status.Snapshot) void {
    _ = captureLinks(out, null);
}

/// Keep neighbor details and address lifetimes in the same generation.
pub fn snapshotTables(out: *status.Tables) void {
    out.neighbors.counts = @splat(0);
    out.now = captureLinks(&out.snapshot, &out.neighbors);
}

fn captureLinks(out: *status.Snapshot, neighbors: ?*status.Neighbors) u64 {
    out.count = 0;
    const network = interfaces.inventory() orelse return 0;
    network.lock.lock();
    defer network.lock.unlock();
    const now = time.uptimeUs();
    const local = &out.rows[0];
    local.* = .{ .info = linkInfoLocked(network, links.loopback) catch unreachable };
    local.info.config.info.rx_frames +%= local.info.ipv6.local;
    local.info.config.info.tx_frames +%= local.info.ipv6.local;
    out.count = 1;
    for (network.all()) |iface| {
        local.rx_bytes +%= iface.stack.loopback.bytes +% iface.stack6.local_bytes;
        if (iface.device == null) continue;
        const row = &out.rows[out.count];
        row.* = .{
            .info = linkInfoLocked(network, iface.index) catch unreachable,
            .rx_bytes = iface.received_bytes,
            .tx_bytes = iface.sent_bytes,
            .multicast = iface.rx_multicast,
        };
        if (!iface.failed) {
            if (neighbors) |cache| {
                const slot = links.slotForIndex(iface.index).?;
                cache.counts[slot] = iface.stack6.config.cache.snapshot(&cache.entries[slot]);
            }
            if (iface.stack.activeNeighbor(now)) |peer| {
                row.arp_ip = peer.ip;
                row.arp_mac = peer.mac;
            }
        }
        out.count += 1;
    }
    local.tx_bytes = local.rx_bytes;
    return now;
}

fn linkInfoLocked(network: *const Network, index: u32) error{NoDevice}!native.LinkInfo {
    if (index == links.loopback) {
        var info: native.LinkInfo = .{ .index = index, .flags = 0x49, .mtu = 1500 };
        info.config.info.address = native.loopback_address;
        info.config.info.prefix_len = 8;
        for (network.all()) |iface| {
            info.config.info.rx_frames +%= iface.stack.loopback.packets;
            info.config.info.tx_frames +%= iface.stack.loopback.packets;
            info.ipv6.local +%= iface.stack6.config.info.local;
        }
        return info;
    }
    const iface = network.hardware(index) orelse return error.NoDevice;
    return .{ .index = index, .irq = iface.device.?.irq, .flags = if (iface.failed) 0x1002 else 0x1043, .config = try configFor(iface), .ipv6 = iface.stack6.snapshot() };
}

/// Copy addresses in packet-info index order, leaving holes for absent
/// links. All entries observe the same generation of the DHCP leases.
pub fn ipv4Addresses() error{NoDevice}![links.capacity + 1]u32 {
    const network = interfaces.inventory() orelse return error.NoDevice;
    network.lock.lock();
    defer network.lock.unlock();
    var result: [links.capacity + 1]u32 = @splat(0);
    result[links.loopback - 1] = native.loopback_address;
    for (network.all()) |iface| {
        if (iface.device != null) result[iface.index - 1] = iface.stack.address;
    }
    return result;
}

/// Read only the cache belonging to the requested physical device.
pub fn linkNeighbors(index: u32, records: []native.Neighbor6) error{NoDevice}!usize {
    const network = interfaces.inventory() orelse return error.NoDevice;
    const iface = network.hardware(index) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.config.cache.snapshot(records);
}

fn configFor(iface: *const Interface) error{NoDevice}!native.NetConfig {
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
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    var info: native.LoopbackInfo = .{};
    for (interfaces.inventory().?.all()) |link| {
        inline for (@typeInfo(native.LoopbackInfo).@"struct".field_names) |name| @field(info, name) +%= @field(link.stack.loopback, name);
    }
    return info;
}

/// Return a coherent count of link traffic and local group deliveries.
pub fn groupStats() error{NoDevice}!native.GroupStats {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    var info: native.GroupStats = .{};
    for (interfaces.inventory().?.all()) |link| {
        inline for (@typeInfo(native.GroupStats).@"struct".field_names) |name| @field(info, name) +%= @field(link.stack.group_stats, name);
    }
    return info;
}

/// Include pre-bind subscriptions but never expose endpoint storage.
pub fn udpGroups(records: []native.GroupInfo) error{NoDevice}!usize {
    const iface = first() orelse return error.NoDevice;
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
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    const network = interfaces.inventory().?;
    var count = iface.stack.tcpEndpoints(records);
    for (iface.stack.ports.slots) |slot| {
        const ep = slot orelse continue;
        if (ep.dropped.load(.acquire)) continue;
        if (count == records.len) return count;
        records[count] = .{
            .local_address = ep.localAddress(network.owner(ep.connected_link).stack.address).ip,
            .local_port = ep.local.port,
            .remote_address = if (ep.peer) |peer| peer.ip else 0,
            .remote_port = if (ep.peer) |peer| peer.port else 0,
            .state = if (ep.peer == null) .udp_bound else .udp_connected,
            .udp_drops = ep.drops,
            .rx_bytes = ep.queuedBytes(),
            .rx_packets = @intCast(ep.count),
        };
        count += 1;
    }
    return count;
}

/// Copy TCP counters under the same lock as sequence and window updates.
pub fn tcpStats(records: []native.TcpStats) error{NoDevice}!usize {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack.tcpStats(records);
}

const ExchangeError = error{ InvalidArgument, AddressNotAvailable, NetworkUnreachable, NoDevice, ConnectionRefused, IoError, Busy, InvalidAddress, InvalidSize, TimedOut, WouldBlock, Interrupted };

/// Runs a bounded ARP/ICMP exchange and reports wire time after ARP.
pub fn ping(target: u32) ExchangeError!u64 {
    return exchange(0, target, 0, &.{}, 0);
}

/// Send an echo constrained to the requested adapter.
pub fn pingOn(index: u32, target: u32) ExchangeError!u64 {
    return exchange(index, target, 0, &.{}, 0);
}

/// The caller owns the bounce buffer throughout the synchronous exchange.
pub fn udpExchange(target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!usize {
    if (port == 0 or size > buffer.len) return error.InvalidSize;
    return @intCast(try exchange(0, target, port, buffer, size));
}

// The worker timestamps replies independently of the calling CPU's tick.
// The pending slot stays reserved while the caller sleeps without locks.
fn exchange(index: u32, target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!u64 {
    const iface = try lockRoute(index, .{ .v4 = 0 }, .{ .v4 = target });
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
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.snapshot();
}

/// Copy only live IPv6 neighbors, clipped to the caller's capacity.
pub fn neighbors6(records: []native.Neighbor6) error{NoDevice}!usize {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.config.cache.snapshot(records);
}

/// Copy IPv6 datagram endpoints without exposing the table or its lock.
pub fn udp6Info(records: []native.Udp6Info) error{NoDevice}!usize {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    const network = interfaces.inventory().?;
    var count: usize = 0;
    for (iface.stack6.ports.slots) |slot| {
        const ep = slot orelse continue;
        if (ep.dropped.load(.acquire)) continue;
        if (count == records.len) break;
        const local = ep.localAddress(&network.owner(ep.connected_link).stack6.config);
        const peer = ep.peer orelse @import("udp/udp6.zig").Address{};
        records[count] = .{
            .local = local.ip,
            .port = local.port,
            .scope = local.scope,
            .peer = peer.ip,
            .peer_port = peer.port,
            .peer_scope = peer.scope,
            .queued = @intCast(ep.count),
            .memberships = @intCast(ep.memberships.count),
            .drops = ep.drops,
        };
        count += 1;
    }
    return count;
}

/// Bound resolution separately from the echo reply timeout. A request
/// reserves the ICMPv6 slot only after a neighbor is available.
pub fn ping6(dest: Address6, scope: u32) !u64 {
    return ping6On(scope, dest, scope);
}

/// Select an egress link independently of an IPv6 address's scope ID.
pub fn ping6On(index: u32, dest: Address6, scope: u32) !u64 {
    const iface = try lockRoute(try routes.combine(index, scope), .{ .v6 = .any }, .{ .v6 = dest });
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
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    return iface.stack6.tcpInfo(records);
}

/// UDP over IPv4, with the same queue reservations as IPv6.
pub const Datagram = @import("udp/datagram.zig").File(false);
/// UDP over IPv6, including scoped multicast memberships.
pub const Datagram6 = @import("udp/datagram.zig").File(true);

const stream_api = @import("tcp/stream.zig");
const StreamError = stream_api.StreamError;
/// Timeout shared by active opens and transport reclamation.
pub const stream_timeout_us = stream_api.stream_timeout_us;
/// Retained TCP connection with serialized reader and writer reservations.
pub const TcpStream = stream_api.TcpStream;

/// Reserves a port and optionally enables passive opens in the same lock scope.
pub fn tcpBind(local: streams.Address, backlog: ?usize) !*TcpListener {
    const iface = try lockRoute(local.device, local.ip, local.ip);
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    const now = time.uptimeUs();
    try stream_api.serviceTcp(iface, now);
    const binding = try iface.allocator.create(TcpListener);
    errdefer iface.allocator.destroy(binding);
    switch (local.ip) {
        .v4 => |ip| {
            if (ip != 0 and !iface.stack.isLocal(ip)) return error.AddressNotAvailable;
            try iface.stack.connections.bind(binding, local, now);
        },
        .v6 => try iface.stack6.bindTcp(binding, local, now),
    }
    if (backlog) |limit| binding.listen(limit);
    return binding;
}

// A failed adapter cannot invalidate a wildcard listener with another
// live interface. Address-bound listeners must still own their source.
fn listenerAvailable(binding: *const TcpListener) bool {
    const network = interfaces.inventory().?;
    const local = binding.local;
    _ = network.select(local.device, local.ip, local.ip) catch return false;
    return true;
}

/// Enables or resizes a listener without dropping previously queued peers.
pub fn tcpListen(binding: *TcpListener, backlog: usize) !void {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (!listenerAvailable(binding)) return error.IoError;
    binding.listen(backlog);
}

/// Reads the listener state under the same mutex as backlog changes.
pub fn isListening(binding: *TcpListener) bool {
    const iface = first() orelse return false;
    iface.lock.lock();
    defer iface.lock.unlock();
    return binding.backlog != 0;
}

/// A listener becomes readable only when accept can take a live connection.
pub fn pollBinding(binding: *TcpListener, waiter: ?*io_wait.Waiter) u16 {
    if (waiter) |w| w.watch(binding);
    const iface = first() orelse return posix.POLLERR;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (!listenerAvailable(binding)) return posix.POLLERR;
    if (binding.backlog == 0) return posix.POLLHUP;
    for (binding.ready[0..binding.count]) |flow| {
        if (flow.client.failed == null) return posix.POLLIN;
    }
    return 0;
}

/// Accepts in handshake completion order. The caller pins the listening file
/// across waits. Timeout and copy failures must not publish a partial file.
pub fn tcpAccept(binding: *TcpListener, wait_us: u64, dont_wait: bool) !*TcpStream {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (binding.backlog == 0) return error.InvalidArgument;
    const start_us = time.uptimeUs();
    while (true) {
        if (!listenerAvailable(binding)) return error.IoError;
        if (binding.count != 0) {
            const flow = binding.ready[0];
            if (flow.client.failed != null) {
                const owner: *TcpStream = @fieldParentPtr("flow", flow);
                try stream_api.serviceFlow(owner.iface, flow, time.uptimeUs());
                continue;
            }
            const stream: *TcpStream = @fieldParentPtr("flow", flow);
            binding.unlink(flow);
            stream.initHeader();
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
    return tcpConnectOn(target, port, binding, dont_wait, 0);
}

/// Pin an active flow to the adapter chosen from the live routing data.
pub fn tcpConnectOn(target: streams.Ip, port: u16, binding: ?*TcpListener, dont_wait: bool, index: u32) StreamError!*TcpStream {
    const device = try routes.combine(index, if (binding) |b| b.local.device else 0);
    const iface = try lockRoute(device, if (binding) |b| b.local.ip else target.any(), target);
    defer iface.lock.unlock();
    if (target == .v4 and iface.stack.address == 0 and !iface.stack.isLocal(target.v4)) return error.WouldBlock;
    try stream_api.serviceTcp(iface, time.uptimeUs());
    const table = iface.connections(target);
    if (table.count() == native.tcp_capacity) return error.NoBufferSpace;
    if (binding) |bound| {
        if (bound.backlog != 0) return error.InvalidArgument;
    }
    const stream = try stream_api.newStream(iface, target, port, if (binding) |bound| bound.local.port else 0);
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
        try stream.waitConnected(deadline);
    }
    stream.initHeader();
    return stream;
}
