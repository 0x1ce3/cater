//! Layer 3 IPv4, ARP, ICMP, DHCP, UDP and TCP for Ethernet and loopback.
//! The owner serializes calls. Pending datagrams are copied into the stack.
//! IP integers use the first octet as the MSB.

const std = @import("std");
const mem = std.mem;
const net = @import("../../drivers/net/device.zig");
const dhcp = @import("dhcp.zig");
const tcp = @import("tcp.zig");
const udp = @import("udp.zig");
const groups = @import("ip_group.zig");
const Igmp = @import("igmp.zig").Host;
const ip_address = @import("ip_address.zig");
const native = @import("../../abi/native.zig");
const max_payload = native.udp_max_payload;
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
    source: u32,
    refused: bool = false,
    target: u32,
    hop: u32,
    sent_us: ?u64 = null,
    rtt_us: ?u64 = null,
    port: u16 = 0,
    local: u16 = 0,
    size: usize = 0,
    invalidated: bool = false,
    // The ARP wait can outlive a socket association. Never retain a
    // pointer to a table slot while the interface mutex is released.
    sender: ?u64 = null,
    options: udp.Transmit = .{},
};

/// Per-connection IPv4 routing state. The caller owns this storage until
/// detachTcp, including during ARP resolution and deferred close.
pub const TcpFlow = struct {
    client: tcp.Client,
    source: u32 = 0,
    hop: u32 = 0,
    mac: ?Mac = null,
    listener: ?*TcpListener = null,

    fn endpoint(flow: *const TcpFlow) native.EndpointInfo {
        const c = &flow.client;
        return .{
            .local_address = flow.source,
            .local_port = c.local,
            .remote_address = c.target,
            .remote_port = c.port,
            .rx_bytes = @intCast(c.buffered),
            .tx_bytes = if (c.connected and !c.sent_fin) @intCast(c.snd -% c.una) else 0,
            .state = flow.state(),
            .retries = c.retries,
            .peer_window = c.peer_window,
        };
    }

    fn state(self: *const TcpFlow) native.EndpointState {
        const c = &self.client;
        if (c.failed != null) return .failed;
        if (c.passive and !c.connected) return .syn_received;
        if (!c.connected) return if (c.outstanding()) .syn_sent else .resolving;
        if (c.complete()) return .closed;
        if (c.sent_fin and c.peer_fin) return .closing;
        if (c.sent_fin) return if (c.outstanding()) .fin_wait_1 else .fin_wait_2;
        return if (c.peer_fin) .close_wait else .established;
    }
};

const tcp_capacity = native.tcp_capacity;

/// A bound port outlives its file until the interface reaps all pending
/// children. Accepted flows immediately become independent of the listener.
pub const TcpListener = struct {
    local: udp.Address,
    dropped: std.atomic.Value(bool) = .init(false),
    backlog: usize = 0,
    pending: usize = 0,
    ready: [tcp_capacity]*TcpFlow = undefined,
    count: usize = 0,

    /// Existing children keep their reservations when the backlog shrinks.
    pub fn listen(self: *TcpListener, limit: usize) void {
        self.backlog = std.math.clamp(limit, 1, tcp_capacity);
    }

    fn enqueue(self: *TcpListener, flow: *TcpFlow) void {
        std.debug.assert(self.count < self.pending);
        self.ready[self.count] = flow;
        self.count += 1;
    }

    /// Unlinks a failed handshake, abandoned child or accepted connection.
    pub fn unlink(self: *TcpListener, flow: *TcpFlow) void {
        std.debug.assert(flow.listener == self);
        if (flow.client.connected) {
            const i = mem.indexOfScalar(*TcpFlow, self.ready[0..self.count], flow) orelse unreachable;
            self.count -= 1;
            mem.copyForwards(*TcpFlow, self.ready[i..self.count], self.ready[i + 1 .. self.count + 1]);
        }
        self.pending -= 1;
        flow.listener = null;
    }

    /// Last file release can occur in a non-sleepable context.
    pub fn release(self: *TcpListener) void {
        self.dropped.store(true, .release);
    }
};

/// One pending probe and independent TCP clients share the interface.
/// Each table entry is pinned until the interface owner detaches it.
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

    loopback: native.LoopbackInfo = .{},
    group_stats: native.GroupStats = .{},
    memberships: Igmp = .{},
    sequence: u16 = 0,
    flows: [tcp_capacity]?*TcpFlow = @splat(null),
    bindings: [native.listener_capacity]?*TcpListener = @splat(null),
    allocate_flow: ?*const fn (*Stack, u32, tcp.Opening) ?*TcpFlow = null,
    tcp_port: u16 = 49152,
    recent: [2 * tcp_capacity]?tcp.TimeWait = @splat(null),
    recent_index: usize = 0,

    // Share the port table's optional hook so packet logic stays independent
    // of the scheduler. Keys identify only the affected endpoint or probe.
    fn changed(self: *const Stack, key: *const anyopaque) void {
        if (self.ports.notify) |wake| wake(key);
    }

    /// Route changes and device errors can affect every waiting operation.
    pub fn wakeAll(self: *const Stack) void {
        self.changed(self);
        self.changed(&self.pending);
        for (self.ports.slots) |slot| if (slot) |ep| self.changed(ep);
        for (self.flows) |slot| if (slot) |flow| self.changed(flow);
        for (self.bindings) |slot| if (slot) |server| self.changed(server);
    }

    /// Local routes are usable without an Ethernet device or a DHCP lease.
    pub fn isLocal(self: *const Stack, ip: u32) bool {
        return ip_address.local(ip, self.address);
    }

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

    fn header(self: *const Stack, dst: Mac, source: u32, target: u32, proto: u8, len: usize, options: udp.Transmit, out: *Frame) void {
        self.ethernet(dst, 0x0800, out);
        const ip = out[14..34];
        @memset(ip, 0);
        ip[0] = 0x45;
        put16(ip[2..], @intCast(20 + len));
        put16(ip[6..], 0x4000); // Don't fragment.
        ip[1] = options.tos;
        ip[8] = options.ttl;
        ip[9] = proto;
        put32(ip[12..], source);
        put32(ip[16..], target);
        put16(ip[10..], checksum(ip));
    }

    // The payload already occupies the frame starting at byte 42.
    fn udpFrame(self: *const Stack, dst: Mac, source: u32, target: u32, local: u16, port: u16, size: usize, options: udp.Transmit, out: *Frame) usize {
        self.header(dst, source, target, 17, 8 + size, options, out);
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

    fn applyLease(self: *Stack, now: u64) void {
        const lease = self.client_state.lease;
        const address = if (lease) |l| l.address else 0;
        const mask = if (lease) |l| l.mask else 0;
        const gateway = if (lease) |l| l.gateway else 0;
        if (address == self.address and mask == self.mask and gateway == self.gateway) return;
        self.memberships.reset(address, now);
        self.address = address;
        self.gateway = gateway;
        self.mask = mask;
        self.neighbor = null;
        for (self.ports.slots) |slot| {
            if (slot) |ep| {
                ep.resolving = null;
                ep.last_tx = null;
            }
        }
        if (self.pending) |*probe| {
            if (!ip_address.loopback(probe.target)) probe.invalidated = true;
        }
        for (self.flows) |entry| {
            const flow = entry orelse continue;
            if (ip_address.loopback(flow.source) and ip_address.loopback(flow.client.target)) continue;
            if (flow.client.failed == null) flow.client.failed = error.WouldBlock;
        }
        for (&self.recent) |*slot| {
            const old = slot.* orelse continue;
            if (!ip_address.loopback(old.source) or !ip_address.loopback(old.target)) slot.* = null;
        }
        self.wakeAll();
    }

    fn dhcpFrame(self: *const Stack, out: *Frame) usize {
        const state = &self.client_state;
        state.request(self.mac, out[42..342]);
        if (state.phase == .renewing) {
            return self.udpFrame(state.lease.?.server_mac, self.address, state.server, 68, 67, 300, .{}, out);
        }
        return self.udpFrame(broadcast, self.address, 0xffffffff, 68, 67, 300, .{}, out);
    }

    /// Advances DHCP retries and removes expired routes before discovery.
    pub fn tick(self: *Stack, now: u64, out: *Frame) usize {
        for (self.ports.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.resolving != null and now >= ep.retry_us) {
                ep.resolving = null;
                self.changed(ep);
            }
        }
        const send = self.client_state.tick(now);
        self.applyLease(now);
        return if (send) self.dhcpFrame(out) else 0;
    }

    fn sendProbe(self: *Stack, dst: Mac, now: u64, out: *Frame) usize {
        self.pending.?.sent_us = now;
        self.changed(&self.pending);
        const probe = self.pending.?;
        if (probe.port != 0) {
            @memcpy(out[42..][0..probe.size], self.payload[0..probe.size]);
            const len = self.udpFrame(dst, probe.source, probe.target, probe.local, probe.port, probe.size, probe.options, out);
            if (probe.sender) |sender| self.ports.noteSend(sender, .{ .ip = probe.target, .port = probe.port }, .{ .ip = probe.source, .port = probe.local }, out[34..42].*);
            return len;
        }
        self.header(dst, probe.source, probe.target, 1, 16, .{}, out);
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
        return self.beginProbe(target, 0, null, "", .{}, now, out);
    }

    /// Sends one unfragmented datagram after resolving its next hop.
    pub fn beginUdp(self: *Stack, target: u32, port: u16, data: []const u8, now: u64, out: *Frame) error{ Busy, InvalidAddress, InvalidSize }!usize {
        if (port == 0 or data.len > max_payload) return error.InvalidSize;
        return self.beginProbe(target, port, null, data, .{}, now, out);
    }

    /// Reports the native exchange port reserved for a matching reply.
    pub fn nativePort(self: *const Stack) u16 {
        const probe = self.pending orelse return 0;
        return if (probe.sender != null or probe.port == 0) 0 else probe.local;
    }

    /// Reconcile all local subscribers and build one report with the IPv4
    /// Router Alert option. The protocol timer owns retries and final leaves.
    pub fn membershipFrame(self: *Stack, now: u64, out: *Frame) usize {
        if (self.address == 0) return 0;
        const message = self.memberships.tick(&self.ports, now) orelse return 0;
        const leaving = message.kind == 0x17;
        const target = if (leaving) groups.all_routers else message.address;
        self.header(groups.mac(target), self.address, target, 2, 12, .{ .ttl = 1 }, out);
        const ip = out[14..38];
        ip[0] = 0x46;
        put16(ip[10..], 0);
        put32(ip[20..], 0x94040000);
        put16(ip[10..], checksum(ip));
        const igmp = out[38..46];
        igmp[0] = message.kind;
        igmp[1] = 0;
        put16(igmp[2..], 0);
        put32(igmp[4..], message.address);
        put16(igmp[2..], checksum(igmp));
        @memset(out[46..60], 0);
        if (leaving) self.group_stats.leaves +%= 1 else self.group_stats.reports +%= 1;
        return 60;
    }

    fn groupDatagram(self: *Stack, ep: *udp.Endpoint, peer: udp.Address, data: []const u8, options: udp.Transmit, path: groups.Route, now: u64, out: *Frame) DatagramTx {
        ep.resolving = null;
        if (path.loop) {
            self.group_stats.local +%= 1;
            self.ports.fanout(peer.port, .{ .ip = path.source.address, .port = ep.local.port }, .{
                .destination = peer.ip,
                .local_ip = path.source.address,
                .ifindex = path.source.index,
                .arrival_us = now,
                .ttl = path.ttl,
                .tos = options.tos,
            }, data, &self.group_stats);
        }
        if (!path.external()) return .local;
        const dst = if (path.group) groups.mac(peer.ip) else broadcast;
        if (path.group) self.group_stats.multicast_tx +%= 1 else self.group_stats.broadcast_tx +%= 1;
        @memcpy(out[42..][0..data.len], data);
        var control = options;
        control.ttl = path.ttl;
        return .{ .packet = self.udpFrame(dst, path.source.address, peer.ip, ep.local.port, peer.port, data.len, control, out) };
    }

    /// Group delivery can finish without emitting a frame.
    pub const DatagramTx = union(enum) { packet: usize, arp: usize, local };

    /// A cache miss on a blocking socket reserves the native probe slot.
    /// Nonblocking sends retain only the next hop and never queue the payload.
    pub fn beginDatagram(self: *Stack, ep: *udp.Endpoint, peer: udp.Address, data: []const u8, options: udp.Transmit, dont_wait: bool, now: u64, out: *Frame) !DatagramTx {
        const local = ep.local;
        if (peer.port == 0 or local.port == 0) return error.InvalidAddress;
        if (data.len > max_payload) return error.MessageTooLarge;
        const request = groups.Interface{ .address = options.source, .index = options.ifindex };
        if (try groups.route(self.address, self.mask, ep.settings, local.ip, peer.ip, request, options.ttl)) |path|
            return self.groupDatagram(ep, peer, data, options, path, now, out);
        if (!ip_address.overlaps(local.ip, options.source)) return error.AddressNotAvailable;
        const source = try ip_address.source(if (options.source != 0) options.source else local.ip, peer.ip, self.address);
        const ifindex = if (self.isLocal(peer.ip)) native.loopback_index else native.ethernet_index;
        if (options.ifindex != 0 and options.ifindex != ifindex) return error.NoDevice;
        const hop = try self.route(peer.ip);
        if (self.cachedMac(hop, now)) |mac| {
            ep.resolving = null;
            @memcpy(out[42..][0..data.len], data);
            const len = self.udpFrame(mac, source, peer.ip, local.port, peer.port, data.len, options, out);
            self.ports.noteSend(ep.generation, peer, .{ .ip = source, .port = local.port }, out[34..42].*);
            return .{ .packet = len };
        }
        if (!dont_wait) return .{ .arp = try self.beginProbe(peer.ip, peer.port, ep, data, options, now, out) };
        if (ep.resolving == hop and !ep.writable(now)) return error.WouldBlock;
        ep.resolving = hop;
        ep.retry_us = now +| 1_000_000;
        return .{ .arp = self.arp(hop, null, out) };
    }

    fn cachedMac(self: *const Stack, hop: u32, now: u64) ?Mac {
        if (self.isLocal(hop)) return self.mac;
        const peer = self.neighbor orelse return null;
        return if (peer.ip == hop and now -| peer.learned_us < cache_us) peer.mac else null;
    }

    fn beginProbe(self: *Stack, target: u32, port: u16, sender: ?*const udp.Endpoint, data: []const u8, options: udp.Transmit, now: u64, out: *Frame) error{ Busy, InvalidAddress }!usize {
        if (self.pending != null) return error.Busy;
        const hop = try self.route(target);
        self.sequence +%= 1;
        self.pending = .{
            .source = ip_address.preferred(target, self.address),
            .target = target,
            .hop = hop,
            .port = port,
            .local = if (sender) |ep| ep.local.port else if (port != 0) self.ports.ephemeral(0) else 0,
            .size = data.len,
            .sender = if (sender) |ep| ep.generation else null,
            .options = options,
        };
        @memcpy(self.payload[0..data.len], data);
        if (self.cachedMac(hop, now)) |mac| return self.sendProbe(mac, now, out);
        return self.arp(hop, null, out);
    }

    /// Validate before changing the peer or reserving a local port.
    pub fn validatePeer(self: *const Stack, peer: udp.Address) !void {
        if (peer.port == 0) return error.InvalidAddress;
        _ = try self.route(peer.ip);
    }

    fn route(self: *const Stack, target: u32) error{InvalidAddress}!u32 {
        if (self.isLocal(target)) return target;
        if (self.address == 0 or !self.unicast(target)) return error.InvalidAddress;
        const hop = if (self.onLink(target)) target else self.gateway;
        if (!self.unicast(hop)) return error.InvalidAddress;
        return hop;
    }

    fn tcpFrame(self: *const Stack, mac: Mac, source: u32, target: u32, size: usize, out: *Frame) usize {
        if (size == 0) return 0;
        self.header(mac, source, target, 6, size, .{}, out);
        const packet = out[34..][0..size];
        put16(packet[16..], transportChecksum(source, target, 6, packet));
        const end = 34 + size;
        if (end < 60) @memset(out[end..60], 0);
        return @max(60, end);
    }

    /// Wraps a segment using the route pinned by this open.
    pub fn wrapTcp(self: *const Stack, flow: *const TcpFlow, size: usize, out: *Frame) usize {
        if (size == 0) return 0;
        std.debug.assert(self.isLocal(flow.source));
        return self.tcpFrame(flow.mac.?, flow.source, flow.client.target, size, out);
    }

    fn sendSyn(self: *Stack, flow: *TcpFlow, now: u64, out: *Frame) usize {
        const stream = &flow.client;
        const iss = @as(u32, @truncate(now)) +% (@as(u32, stream.local) << 16);
        return self.wrapTcp(flow, stream.open(iss, now, out[34..]), out);
    }

    fn binding(self: *const Stack, address: udp.Address) ?*TcpListener {
        for (self.bindings) |slot| {
            const listener = slot orelse continue;
            if (listener.local.port == address.port and ip_address.overlaps(listener.local.ip, address.ip)) return listener;
        }
        return null;
    }

    /// Reserve a wildcard, loopback or Ethernet address for a stream socket.
    pub fn bindTcp(self: *Stack, listener: *TcpListener, local: udp.Address, now: u64) !void {
        if (local.ip != 0 and !self.isLocal(local.ip)) return error.AddressNotAvailable;
        if (local.port != 0) {
            if (self.binding(local) != null) return error.AddressInUse;
            for (self.flows) |entry| {
                const flow = entry orelse continue;
                // An accepted child may survive a server restart.
                if (!flow.client.passive and flow.client.local == local.port and ip_address.overlaps(local.ip, flow.source)) return error.AddressInUse;
            }
        }
        for (&self.bindings) |*slot| {
            if (slot.* != null) continue;
            listener.* = .{ .local = .{ .ip = local.ip, .port = if (local.port == 0) self.freeTcpPort(now) else local.port } };
            slot.* = listener;
            return;
        }
        return error.NoBufferSpace;
    }

    fn incomingTcp(self: *Stack, src: Mac, sender: u32, dest: u32, body: []const u8, now: u64, out: *Frame) usize {
        const request = tcp.Opening.parse(body) orelse return 0;
        const server = self.binding(.{ .ip = dest, .port = request.local }) orelse
            return self.tcpFrame(src, dest, sender, request.refuse(out[34..]), out);
        if (server.backlog == 0 or server.dropped.load(.acquire))
            return self.tcpFrame(src, dest, sender, request.refuse(out[34..]), out);
        // A full queue silently drops the SYN so a peer can retry later.
        if (server.pending >= server.backlog) return 0;
        const allocate = self.allocate_flow orelse return 0;
        for (&self.flows) |*slot| {
            if (slot.* != null) continue;
            const flow = allocate(self, sender, request) orelse return 0;
            flow.source = dest;
            flow.mac = src;
            flow.listener = server;
            server.pending += 1;
            slot.* = flow;
            const iss = @as(u32, @truncate(now)) +% (@as(u32, request.local) << 16) +% request.remote;
            return self.wrapTcp(flow, flow.client.answer(request, iss, now, out[34..]), out);
        }
        return 0;
    }

    fn freeTcpPort(self: *Stack, now: u64) u16 {
        // Active and recently closed endpoints occupy only a small fraction
        // of the ephemeral range. TCP must never advance the ICMP sequence.
        next: while (true) {
            const port = self.tcp_port;
            self.tcp_port = if (port == 65535) 49152 else port + 1;
            if (self.binding(.{ .ip = 0, .port = port }) != null) continue;
            for (self.flows) |entry| {
                const flow = entry orelse continue;
                if (flow.client.local == port) continue :next;
            }
            for (self.recent) |entry| {
                const old = entry orelse continue;
                if (old.local == port and now < old.expires) continue :next;
            }
            return port;
        }
    }

    /// Registers the tuple before the first transmission. A failed open must
    /// detach only its own entry, even if another caller opened while it slept.
    pub fn beginTcp(self: *Stack, flow: *TcpFlow, now: u64, out: *Frame) error{ NoBufferSpace, InvalidAddress, AddressInUse, AddressNotAvailable }!usize {
        const stream = &flow.client;
        if (stream.port == 0) return error.InvalidAddress;
        const hop = try self.route(stream.target);
        flow.source = try ip_address.source(flow.source, stream.target, self.address);
        if (self.isLocal(stream.target) and self.tcpCount() + 2 > tcp_capacity and
            self.binding(.{ .ip = stream.target, .port = stream.port }) != null) return error.NoBufferSpace;
        if (stream.local == 0) {
            stream.local = self.freeTcpPort(now);
            if (flow.source == stream.target and stream.local == stream.port) stream.local = self.freeTcpPort(now);
        } else {
            if (flow.source == stream.target and stream.local == stream.port) return error.AddressInUse;
            for (self.flows) |entry| {
                const other = entry orelse continue;
                if (other.source == flow.source and other.client.local == stream.local) return error.AddressInUse;
            }
            for (self.recent) |entry| {
                const old = entry orelse continue;
                if (old.source == flow.source and old.local == stream.local and old.target == stream.target and
                    old.port == stream.port and now < old.expires) return error.AddressInUse;
            }
        }
        for (&self.flows) |*slot| {
            if (slot.* != null) continue;
            flow.hop = hop;
            flow.mac = self.cachedMac(hop, now);
            slot.* = flow;
            if (flow.mac != null) return self.sendSyn(flow, now, out);
            stream.deadline = now + 1_000_000;
            return self.arp(hop, null, out);
        }
        return error.NoBufferSpace;
    }

    /// Advances just this flow's resolution and retransmission deadlines.
    pub fn tickTcp(self: *Stack, flow: *TcpFlow, now: u64, out: *Frame) usize {
        const stream = &flow.client;
        if (stream.failed != null) return 0;
        defer if (stream.failed != null) self.changed(flow);
        if (flow.mac == null) {
            if (now < stream.deadline) return 0;
            if (stream.retries != 0) {
                stream.failed = error.TimedOut;
                return 0;
            }
            stream.retries = 1;
            stream.deadline = now + 1_000_000;
            return self.arp(flow.hop, null, out);
        }
        // A single ARP response can resolve multiple pending opens. Each
        // additional SYN gets its own transmit buffer on the next timer pass.
        if (!stream.connected and !stream.outstanding()) return self.sendSyn(flow, now, out);
        return self.wrapTcp(flow, stream.tick(now, out[34..]), out);
    }

    /// Reclaims only the matching slot and preserves final ACKs separately.
    pub fn detachTcp(self: *Stack, flow: *TcpFlow, now: u64) void {
        for (&self.flows) |*slot| {
            if (slot.* != flow) continue;
            if (flow.listener) |listener| listener.unlink(flow);
            if (flow.client.complete()) {
                self.recent[self.recent_index] = flow.client.timeWait(flow.source, now);
                self.recent_index = (self.recent_index + 1) % self.recent.len;
            }
            slot.* = null;
            return;
        }
        unreachable;
    }

    /// Counts registered streams, including handshakes and deferred close.
    pub fn tcpCount(self: *const Stack) usize {
        var count: usize = 0;
        for (self.flows) |entry| count += @intFromBool(entry != null);
        return count;
    }

    /// TCP rows retain the original endpoint layout and add lifetime counters.
    pub fn tcpStats(self: *const Stack, records: []native.TcpStats) usize {
        var count: usize = 0;
        for (self.flows) |slot| {
            const flow = slot orelse continue;
            if (count == records.len) break;
            const c = &flow.client;
            records[count] = .{
                .endpoint = flow.endpoint(),
                .acked = c.acked,
                .received = c.received,
                .srtt_us = @intCast(c.srtt),
                .rto_us = @intCast(c.rto),
                .cwnd = @intCast(c.cwnd),
                .threshold = @intCast(c.threshold),
                .sparse = @intCast(c.sparse),
                .peak_flight = @intCast(c.peak_flight),
                .retransmits = c.retransmits,
                .reordered = c.reordered,
                .probes = c.probes,
                .peer_mss = c.peer_mss,
                .receive_window = @intCast(tcp.receive_window - c.buffered),
            };
            count += 1;
        }
        return count;
    }

    /// Copies live transport metadata under the caller's interface mutex.
    /// The returned prefix is independent of subsequent port or slot reuse.
    pub fn endpoints(self: *const Stack, records: []native.EndpointInfo) usize {
        var count: usize = 0;
        for (self.flows) |slot| {
            const flow = slot orelse continue;
            if (count == records.len) return count;
            records[count] = flow.endpoint();
            count += 1;
        }
        for (self.bindings) |slot| {
            const server = slot orelse continue;
            if (server.backlog == 0 or server.dropped.load(.acquire)) continue;
            if (count == records.len) return count;
            records[count] = .{
                .local_address = server.local.ip,
                .local_port = server.local.port,
                .state = .listen,
                .rx_bytes = @intCast(server.count),
                .tx_bytes = @intCast(server.backlog),
                .rx_packets = @intCast(server.pending),
            };
            count += 1;
        }
        for (self.ports.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.dropped.load(.acquire)) continue;
            if (count == records.len) return count;
            records[count] = .{
                .local_address = ep.localAddress(self.address).ip,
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

    /// Returns the completed round-trip time in microseconds, excluding ARP.
    pub fn result(self: *const Stack) ?u64 {
        return if (self.pending) |probe| probe.rtt_us else null;
    }

    /// Releases the probe slot, forgetting an unresponsive peer on timeout.
    pub fn finish(self: *Stack) void {
        if (self.pending) |probe| {
            if (!self.isLocal(probe.target) and probe.rtt_us == null and !(probe.sender != null and probe.sent_us != null)) self.neighbor = null;
        }
        self.pending = null;
    }

    const Ingress = enum { ethernet, broadcast, multicast, loopback };

    /// Consume a locally routed transmission before the driver sees it.
    /// Use two disjoint buffers for the request and reply. A handshake or
    /// deferred FIN can immediately generate another segment under the same
    /// lock, so bound the chain without recursing or growing the kernel stack.
    pub fn dispatchLocal(self: *Stack, tx: *Frame, len: usize, scratch: *Frame, now: u64) bool {
        if (len < 34 or get16(tx[12..]) != 0x0800) return false;
        const target = get32(tx[30..]);
        if (!self.isLocal(target)) {
            if (target >> 24 != 127 and tx[26] != 127) return false;
            self.loopback.dropped +%= 1;
            return true;
        }
        var current = tx;
        var reply = scratch;
        var n = len;
        for (0..16) |_| {
            const ip = current[14..n];
            if (!self.isLocal(get32(ip[12..])) or !self.isLocal(get32(ip[16..]))) break;
            self.loopback.packets +%= 1;
            self.loopback.bytes +%= get16(ip[2..]);
            switch (ip[9]) {
                1 => self.loopback.icmp +%= 1,
                6 => self.loopback.tcp +%= 1,
                17 => self.loopback.udp +%= 1,
                else => {},
            }
            n = self.ipPacket(self.mac, .loopback, ip, now, reply);
            if (n == 0) return true;
            mem.swap(*Frame, &current, &reply);
        }
        self.loopback.dropped +%= 1;
        return true;
    }

    fn portUnreachable(self: *const Stack, sender: u32, dest: u32, ip: []const u8, out: *Frame) usize {
        self.header(self.mac, dest, sender, 1, 36, .{}, out);
        const reply = out[34..70];
        @memset(reply[0..8], 0);
        reply[0] = 3;
        reply[1] = 3;
        @memcpy(reply[8..], ip[0..28]);
        put16(reply[2..], checksum(reply));
        return 70;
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
                for (self.ports.slots) |slot| {
                    const ep = slot orelse continue;
                    if (ep.resolving == ip and !ep.dropped.load(.acquire) and now < ep.retry_us) {
                        self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                        ep.resolving = null;
                        self.changed(ep);
                    }
                }
                var first: ?*TcpFlow = null;
                for (self.flows) |entry| {
                    const flow = entry orelse continue;
                    if (flow.mac != null or flow.client.failed != null or flow.hop != ip) continue;
                    flow.mac = src;
                    if (first == null) first = flow;
                }
                if (self.pending) |probe| {
                    if (!probe.invalidated and probe.sent_us == null and probe.hop == ip) {
                        self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                        return self.sendProbe(src, now, out);
                    }
                }
                const flow = first orelse return 0;
                self.neighbor = .{ .ip = ip, .mac = src, .learned_us = now };
                return self.sendSyn(flow, now, out);
            },
            0x0800 => {
                const dst = data[0..6].*;
                const ingress: Ingress = if (ours)
                    .ethernet
                else if (mem.eql(u8, &dst, &broadcast))
                    .broadcast
                else if (data.len >= 34 and groups.multicast(get32(data[30..])) and mem.eql(u8, &dst, &groups.mac(get32(data[30..]))))
                    .multicast
                else
                    return 0;
                return self.ipPacket(src, ingress, data[14..], now, out);
            },
            else => {},
        }
        return 0;
    }

    fn ipPacket(self: *Stack, src: Mac, ingress: Ingress, ip: []const u8, now: u64, out: *Frame) usize {
        if (ip.len < 28 or ip[8] == 0) return 0;
        const total = get16(ip[2..]);
        // The only supported IPv4 option is Router Alert on IGMP packets.
        const header_len: usize = if (ip[0] == 0x45) 20 else if (ip[0] == 0x46 and ip[9] == 2 and get32(ip[20..]) == 0x94040000) 24 else return 0;
        if (total < header_len + 8 or total > ip.len or get16(ip[6..]) & 0xbfff != 0 or
            checksum(ip[0..header_len]) != 0) return 0;
        const sender = get32(ip[12..]);
        const dest = get32(ip[16..]);
        const internal = ingress == .loopback;
        if (!internal and (!self.unicast(sender) or dest >> 24 == 127)) return 0;
        const local = internal or (ingress == .ethernet and self.address != 0 and dest == self.address);
        const body = ip[header_len..total];
        if (ingress == .multicast and ip[9] == 2) {
            if (self.address == 0 or ip[8] != 1 or body.len != 8 or !self.onLink(sender) or checksum(body) != 0) return 0;
            if (self.memberships.receive(dest, body[0], body[1], get32(body[4..]), now)) self.group_stats.queries +%= 1;
            return 0;
        }
        // A loopback call runs on the sender's syscall stack. Keep transport
        // temporaries in separate frames so only one set is live at a time.
        return switch (ip[9]) {
            6 => if (local) self.tcpPacket(src, sender, dest, body, now, out) else 0,
            17 => self.udpPacket(src, ingress, local, ip[0..total], now, out),
            1 => if (local) self.icmpPacket(src, sender, dest, internal, body, now, out) else 0,
            else => 0,
        };
    }

    noinline fn tcpPacket(self: *Stack, src: Mac, sender: u32, dest: u32, body: []const u8, now: u64, out: *Frame) usize {
        if (body.len < 20 or transportChecksum(sender, dest, 6, body) != 0) return 0;
        for (self.flows) |entry| {
            const flow = entry orelse continue;
            const stream = &flow.client;
            if (flow.mac == null or flow.source != dest or stream.target != sender or
                stream.local != get16(body[2..]) or stream.port != get16(body)) continue;
            const connected = stream.connected;
            const previous = stream.progress();
            const size = stream.receive(body, now, out[34..]);
            if (!connected and stream.connected) {
                if (flow.listener) |server| {
                    server.enqueue(flow);
                    self.changed(server);
                }
            }
            if (!mem.eql(u32, &previous, &stream.progress())) self.changed(flow);
            return self.wrapTcp(flow, size, out);
        }
        for (&self.recent) |*entry| {
            if (entry.*) |*old| {
                if (old.source != dest) continue;
                const size = old.reply(sender, body, now, out[34..]);
                if (size != 0) return self.tcpFrame(src, dest, sender, size, out);
            }
        }
        return self.incomingTcp(src, sender, dest, body, now, out);
    }

    noinline fn udpPacket(self: *Stack, src: Mac, ingress: Ingress, local: bool, ip: []const u8, now: u64, out: *Frame) usize {
        const body = ip[20..];
        const sender = get32(ip[12..]);
        const dest = get32(ip[16..]);
        const internal = ingress == .loopback;
        if (get16(body[4..]) != body.len or (get16(body[6..]) != 0 and udpChecksum(sender, dest, body) != 0)) return 0;
        const port = get16(body);
        const to = get16(body[2..]);
        const bytes = body[8..];
        if (!internal and ingress != .multicast and port == 67 and to == 68) {
            if (!local and dest != 0xffffffff and (bytes.len < 20 or dest != get32(bytes[16..]))) return 0;
            const send = self.client_state.receive(self.mac, src, bytes, now);
            self.applyLease(now);
            return if (send) self.dhcpFrame(out) else 0;
        }
        if (to == 0 or bytes.len > max_payload) return 0;
        if (!local) {
            if (self.address == 0) return 0;
            if (ingress == .multicast) {
                self.group_stats.multicast_rx +%= 1;
            } else if (ingress == .broadcast and groups.broadcast(dest, self.address, self.mask)) {
                self.group_stats.broadcast_rx +%= 1;
            } else return 0;
            self.ports.fanout(to, .{ .ip = sender, .port = port }, .{
                .destination = dest,
                .local_ip = self.address,
                .arrival_us = now,
                .ttl = ip[8],
                .tos = ip[1],
            }, bytes, &self.group_stats);
            return 0;
        }
        if (to != self.nativePort()) {
            const matched = self.ports.deliver(self.address, to, .{ .ip = sender, .port = port }, .{
                .destination = dest,
                .ifindex = if (internal) native.loopback_index else native.ethernet_index,
                .arrival_us = now,
                .ttl = ip[8],
                .tos = ip[1],
            }, bytes);
            if (!matched and internal) return self.portUnreachable(sender, dest, ip, out);
            return 0;
        }
        const probe = self.pending.?;
        if (probe.invalidated or probe.sent_us == null or probe.rtt_us != null or
            port != probe.port or sender != probe.target or dest != probe.source) return 0;
        @memcpy(self.payload[0..bytes.len], bytes);
        self.pending.?.size = bytes.len;
        self.pending.?.rtt_us = now -| probe.sent_us.?;
        self.changed(&self.pending);
        return 0;
    }

    noinline fn icmpPacket(self: *Stack, src: Mac, sender: u32, dest: u32, internal: bool, icmp: []const u8, now: u64, out: *Frame) usize {
        if (checksum(icmp) != 0) return 0;
        if (icmp[0] == 3 and icmp[1] == 3) {
            // A port-unreachable message quotes the original IP and UDP
            // headers. Only accept a direct reply from the addressed peer.
            if (icmp.len < 36) return 0;
            const quote = icmp[8..28];
            const header_bytes = icmp[28..36];
            if (quote[0] != 0x45 or quote[9] != 17 or checksum(quote) != 0 or
                get16(quote[6..]) & 0xbfff != 0 or get32(quote[12..]) != dest or get32(quote[16..]) != sender or
                @as(usize, get16(header_bytes[4..])) + 20 != get16(quote[2..])) return 0;
            const peer = udp.Address{ .ip = sender, .port = get16(header_bytes[2..]) };
            const origin = udp.Address{ .ip = dest, .port = get16(header_bytes) };
            if (internal and self.nativePort() != 0 and self.nativePort() == origin.port) {
                const probe = &self.pending.?;
                if (probe.source == origin.ip and probe.target == peer.ip and probe.port == peer.port) {
                    probe.refused = true;
                    self.changed(&self.pending);
                }
            } else self.ports.refuse(peer, origin, header_bytes.*);
            return 0;
        }
        if (icmp[1] != 0) return 0;
        if (icmp[0] == 8) {
            self.header(src, dest, sender, 1, icmp.len, .{}, out);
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
        if (probe.invalidated or probe.port != 0 or probe.rtt_us != null or sender != probe.target or dest != probe.source or get16(icmp[4..]) != echo_id or
            get16(icmp[6..]) != self.sequence or mem.readInt(u64, icmp[8..16], .big) != sent) return 0;
        self.pending.?.rtt_us = now -| sent;
        self.changed(&self.pending);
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
    a.header(b.mac, a.address, b.address, 1, 11, .{}, &x);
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

test "reject non-unicast targets before creating a probe" {
    var a = client;
    var x: Frame = undefined;
    for ([_]u32{ 0, 0x7f000000, 0x7fffffff, 0xe0000001, 0xffffffff, 0x0a000200, 0x0a0002ff }) |ip| {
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
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local, 5, .{}, &y);
    for (0..47) |n| _ = a.receive(y[0..n], 4, &x);
    for ([_]usize{ 38, 40, 42, 46 }) |idx| {
        y[idx] ^= 1;
        _ = a.receive(y[0..60], 4, &x);
        y[idx] ^= 1;
    }
    _ = b.udpFrame(a.mac, b.address, a.address, 54, local, 5, .{}, &y);
    _ = a.receive(y[0..60], 4, &x);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local + 1, 5, .{}, &y);
    _ = a.receive(y[0..60], 4, &x);
    _ = b.udpFrame(a.mac, b.address + 1, a.address, 53, local, 5, .{}, &y);
    _ = a.receive(y[0..60], 4, &x);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, local, 5, .{}, &y);
    _ = a.receive(y[0..60], 5, &x);
    try testing.expectEqual(3, a.result().?);
    try testing.expectEqualStrings("reply", a.payload[0..a.pending.?.size]);
    a.finish();

    // A late reply cannot satisfy a later exchange to the same endpoint.
    const full: [max_payload]u8 = @splat(0xa5);
    try testing.expectEqual(x.len, try a.beginUdp(b.address, 53, &full, 6, &x));
    _ = a.receive(y[0..60], 7, &x);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, 53, get16(x[34..]), 0, .{}, &y);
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
    return src.tcpFrame(dst.mac, src.address, dst.address, 20 + data.len, out);
}

test "TCP checks endpoints, retransmits after ARP and acknowledges duplicate FIN after detach" {
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var buffers: tcp.Buffers = undefined;
    var flow = TcpFlow{ .client = .{ .target = b.address, .port = 80, .local = 0, .buffers = &buffers } };
    const stream = &flow.client;
    try testing.expectEqual(60, try a.beginTcp(&flow, 0, &tx));
    try testing.expectEqual(60, a.tickTcp(&flow, 1_000_000, &tx));
    try testing.expectEqual(60, b.receive(tx[0..60], 1_000_001, &rx));
    try testing.expectEqual(60, a.receive(rx[0..60], 1_000_002, &tx));
    try testing.expectEqual(6, tx[23]);
    try testing.expectEqual(2, tx[47]);
    try testing.expectEqual(0, transportChecksum(a.address, b.address, 6, tx[34..58]));
    const initial = tx[0..60].*;
    try testing.expectEqual(60, a.tickTcp(&flow, 2_000_002, &tx));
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
    try testing.expectEqual(60, a.wrapTcp(&flow, stream.write("xyz", 2_000_006, tx[34..]), &tx));
    try testing.expectEqual(0, transportChecksum(a.address, b.address, 6, tx[34..57]));
    _ = peerTcp(&rx, &b, &a, port, 301, stream.snd, 0x10, "");
    _ = a.receive(rx[0..60], 2_000_007, &tx);
    try testing.expect(!stream.outstanding());
    _ = a.wrapTcp(&flow, stream.shutdown(2_000_008, tx[34..]), &tx);
    const len = peerTcp(&rx, &b, &a, port, 301, stream.snd, 0x11, "bye");
    try testing.expectEqual(60, a.receive(rx[0..len], 2_000_009, &tx));
    try testing.expect(stream.complete());
    try testing.expectEqualStrings("bye", buffers.recv[0..stream.buffered]);
    a.detachTcp(&flow, 2_000_010);
    try testing.expectEqual(60, a.receive(rx[0..len], 2_000_011, &tx));
    try testing.expectEqual(305, get32(tx[42..]));
    try testing.expectEqual(0, a.receive(rx[0..len], 122_000_011, &tx));
}

test "TCP route changes and ARP timeout unblock the connecting caller" {
    var a = client;
    var tx: Frame = undefined;
    var buffers: tcp.Buffers = undefined;
    var flow = TcpFlow{ .client = .{ .target = 0xc0000212, .port = 80, .local = 0, .buffers = &buffers } };
    const stream = &flow.client;
    _ = try a.beginTcp(&flow, 0, &tx);
    try testing.expectEqual(a.gateway, get32(tx[38..]));
    _ = a.tickTcp(&flow, 1_000_000, &tx);
    _ = a.tickTcp(&flow, 2_000_000, &tx);
    try testing.expectEqual(error.TimedOut, stream.failed.?);
    a.detachTcp(&flow, 2_000_000);
    stream.* = .{ .target = 0xc0000212, .port = 80, .local = 0, .buffers = &buffers };
    _ = try a.beginTcp(&flow, 3_000_000, &tx);
    _ = a.tick(3_000_001, &tx);
    try testing.expectEqual(error.WouldBlock, stream.failed.?);
    try testing.expectEqual(0, a.tickTcp(&flow, 5_000_000, &tx));
    a.detachTcp(&flow, 5_000_001);
}

test "UDP IP headers survive deferred ARP, cached sends and receive queue wrap" {
    var a = client;
    var b = router;
    var x: Frame = undefined;
    var y: Frame = undefined;
    const peer = udp.Address{ .ip = b.address, .port = 8077 };
    const tx = try a.ports.bind(testing.allocator, .{ .ip = 0, .port = 49153 }, a.address, 0);
    defer {
        tx.release();
        a.ports.reap(testing.allocator);
    }
    const rx = try b.ports.bind(testing.allocator, peer, b.address, 0);
    defer {
        rx.release();
        b.ports.reap(testing.allocator);
    }
    try testing.expectError(error.AddressNotAvailable, a.beginDatagram(tx, peer, "invalid", .{ .source = b.address }, false, 0, &x));
    try testing.expect(a.pending == null);
    for (0..9) |i| {
        const options = udp.Transmit{ .ttl = @intCast(11 + i), .tos = @intCast(200 + i), .source = a.address };
        const action = try a.beginDatagram(tx, peer, "udp", options, false, i * 10, &x);
        if (i == 0) {
            _ = b.receive(x[0..action.arp], 1, &y);
            try testing.expectEqual(60, a.receive(y[0..60], 2, &x));
            a.finish();
        } else try testing.expectEqual(60, action.packet);
        try testing.expectEqual(options.tos, x[15]);
        try testing.expectEqual(options.ttl, x[22]);
        try testing.expectEqual(0, checksum(x[14..34]));
        const now = i * 10 + 3;
        _ = b.receive(x[0..60], now, &y);
        const packet = rx.peek().?;
        try testing.expectEqual(udp.Metadata{ .destination = b.address, .port = peer.port, .ttl = options.ttl, .tos = options.tos, .arrival_us = now }, packet.metadata);
        try testing.expectEqualStrings("udp", packet.data[0..packet.len]);
        rx.pop();
    }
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
    try testing.expectEqual(60, (try a.beginDatagram(ep, peer, "", .{}, false, 0, &x)).arp);
    try testing.expectEqual(0x0806, get16(x[12..]));
    _ = b.receive(x[0..60], 1, &y);
    try testing.expectEqual(60, a.receive(y[0..60], 2, &x));
    try testing.expectEqual(ep.local.port, get16(x[34..]));
    try testing.expectEqual(8, get16(x[38..]));
    try testing.expectEqual(0, udpChecksum(a.address, b.address, x[34..42]));
    @memcpy(y[42..45], "one");
    _ = b.udpFrame(a.mac, b.address, a.address, peer.port, ep.local.port, 3, .{}, &y);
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
    try testing.expectEqual(60, (try a.beginDatagram(ep, peer, "two", .{}, false, 6, &x)).packet);
    try testing.expectEqual(ep.local.port, get16(x[34..]));
    try testing.expectEqualStrings("two", x[42..45]);
    try testing.expectEqualStrings("probe", a.payload[0..5]);
    _ = a.receive(y[0..60], 6, &x);
    try testing.expectEqual(2, ep.count);
    try testing.expect(a.result() == null);
    _ = b.udpFrame(a.mac, b.address, a.address, peer.port, a.nativePort(), 3, .{}, &y);
    _ = a.receive(y[0..60], 7, &x);
    try testing.expectEqual(2, a.result().?);
    try testing.expectEqual(2, ep.count);
    a.finish();
}

test "one ARP reply unblocks ICMP and both TCP opens without sharing sequence state" {
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var buffers: [2]tcp.Buffers = undefined;
    var x = TcpFlow{ .client = .{ .target = b.address, .port = 80, .local = 0, .buffers = &buffers[0] } };
    var y = TcpFlow{ .client = .{ .target = 0xc0000211, .port = 80, .local = 0, .buffers = &buffers[1] } };
    _ = try a.begin(b.address, 0, &tx);
    const sequence = a.sequence;
    _ = try a.beginTcp(&x, 1, &tx);
    _ = try a.beginTcp(&y, 2, &tx);
    try testing.expectEqual(sequence, a.sequence);
    try testing.expect(x.client.local != y.client.local);
    _ = b.receive(tx[0..60], 3, &rx);
    try testing.expectEqual(60, a.receive(rx[0..60], 4, &tx));
    try testing.expectEqual(1, tx[23]);
    _ = b.receive(tx[0..60], 5, &rx);
    _ = a.receive(rx[0..60], 6, &tx);
    try testing.expectEqual(2, a.result().?);
    a.finish();
    for ([_]*TcpFlow{ &x, &y }) |flow| {
        try testing.expectEqual(60, a.tickTcp(flow, 7, &tx));
        try testing.expectEqual(2, tx[47]);
        try testing.expectEqual(flow.client.local, get16(tx[34..]));
        try testing.expectEqual(flow.client.target, get32(tx[30..]));
        try testing.expectEqual(0, a.tickTcp(flow, 8, &tx));
    }
    _ = a.tick(9, &tx);
    try testing.expectEqual(error.WouldBlock, x.client.failed.?);
    try testing.expectEqual(error.WouldBlock, y.client.failed.?);
}

test "TCP isolates endpoints, receive windows, retransmissions and timeout cleanup" {
    var a = client;
    const b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var buffers: [2]tcp.Buffers = undefined;
    var x = TcpFlow{ .client = .{ .target = b.address, .port = 80, .local = 0, .buffers = &buffers[0] } };
    var y = TcpFlow{ .client = .{ .target = b.address, .port = 80, .local = 0, .buffers = &buffers[1] } };
    a.neighbor = .{ .ip = b.address, .mac = b.mac, .learned_us = 0 };
    for ([_]*TcpFlow{ &x, &y }) |flow| {
        _ = try a.beginTcp(flow, 1, &tx);
        const stream = &flow.client;
        _ = peerTcp(&rx, &b, &a, stream.local, 100, stream.snd, 0x12, "");
        _ = a.receive(rx[0..60], 2, &tx);
        try testing.expect(stream.connected);
    }
    var other = b;
    other.address += 1;
    _ = peerTcp(&rx, &other, &a, x.client.local, 101, x.client.snd, 0x14, "");
    _ = a.receive(rx[0..60], 3, &tx);
    _ = peerTcp(&rx, &b, &a, x.client.local, 101, x.client.snd, 0x14, "");
    put16(rx[34..], 81);
    put16(rx[50..], 0);
    _ = b.tcpFrame(a.mac, b.address, a.address, 20, &rx);
    _ = a.receive(rx[0..60], 4, &tx);
    try testing.expect(x.client.failed == null);
    _ = x.client.write("stalled", 10, tx[34..]);
    for (0..tcp.receive_window / 1024) |_| {
        const len = peerTcp(&rx, &b, &a, x.client.local, x.client.rcv, x.client.una, 0x10, &(@as([1024]u8, @splat(0x41))));
        _ = a.receive(rx[0..len], 11, &tx);
    }
    try testing.expectEqual(0, get16(tx[48..]));
    try testing.expectEqual(tcp.receive_window, x.client.buffered);
    try testing.expectEqual(0, y.client.buffered);
    _ = a.tickTcp(&x, 1_000_010, &tx);
    try testing.expectEqualStrings("stalled", tx[54..61]);
    var rows: [2]native.EndpointInfo = undefined;
    try testing.expectEqual(1, a.endpoints(rows[0..1]));
    try testing.expectEqual(2, a.endpoints(&rows));
    try testing.expectEqual(.established, rows[0].state);
    try testing.expectEqual(tcp.receive_window, rows[0].rx_bytes);
    try testing.expectEqual(7, rows[0].tx_bytes);
    try testing.expectEqual(1, rows[0].retries);
    try testing.expectEqual(0, rows[1].rx_bytes);
    try testing.expectEqual(0, rows[1].retries);
    var stats: [2]native.TcpStats = undefined;
    try testing.expectEqual(0, a.tcpStats(stats[0..0]));
    try testing.expectEqual(2, a.tcpStats(&stats));
    try testing.expectEqual(rows[0], stats[0].endpoint);
    try testing.expectEqual(1, stats[0].retransmits);
    try testing.expectEqual(0, stats[1].retransmits);
    try testing.expectEqual(7, stats[0].peak_flight);
    try testing.expectEqual(0, stats[0].receive_window);
    try testing.expectEqual(tcp.receive_window, stats[0].received);
    _ = a.tickTcp(&x, 3_000_010, &tx);
    _ = a.tickTcp(&x, 7_000_010, &tx);
    try testing.expectEqual(error.TimedOut, x.client.failed.?);
    a.detachTcp(&x, 7_000_011);
    try testing.expectEqual(1, a.tcpCount());
    _ = peerTcp(&rx, &b, &a, y.client.local, 101, y.client.snd, 0x10, "live");
    try testing.expectEqual(60, a.receive(rx[0..60], 7_000_012, &tx));
    try testing.expectEqualStrings("live", buffers[1].recv[0..y.client.buffered]);
    try testing.expect(y.client.writable() > 0);
}

test "TCP table skips occupied and recently closed ports and wraps without collisions" {
    var a = client;
    var tx: Frame = undefined;
    var buffers: [tcp_capacity + 1]tcp.Buffers = undefined;
    var flows: [tcp_capacity + 1]TcpFlow = undefined;
    a.tcp_port = 65535;
    for (&flows, &buffers) |*flow, *buf| {
        flow.* = .{ .client = .{ .target = router.address, .port = 80, .local = 0, .buffers = buf } };
    }
    for (flows[0..tcp_capacity]) |*flow| _ = try a.beginTcp(flow, 1, &tx);
    const extra = &flows[tcp_capacity];
    try testing.expectEqual(65535, flows[0].client.local);
    try testing.expectEqual(49152, flows[1].client.local);
    try testing.expectError(error.NoBufferSpace, a.beginTcp(extra, 2, &tx));
    flows[0].client.sent_fin = true;
    flows[0].client.peer_fin = true;
    a.detachTcp(&flows[0], 3);
    a.tcp_port = 65535;
    _ = try a.beginTcp(extra, 4, &tx);
    try testing.expectEqual(49152 + tcp_capacity - 1, extra.client.local);
    try testing.expectEqual(tcp_capacity, a.tcpCount());
    for (flows[1..]) |*flow| a.detachTcp(flow, 5);
    try testing.expectEqual(0, a.tcpCount());
}

const PassiveTest = struct {
    stack: Stack = client,
    flows: [3]TcpFlow = undefined,
    buffers: [3]tcp.Buffers = undefined,
    used: usize = 0,
    tx: Frame = undefined,

    fn allocate(stack: *Stack, target: u32, request: tcp.Opening) ?*TcpFlow {
        const self: *PassiveTest = @fieldParentPtr("stack", stack);
        const i = self.used;
        if (i == self.flows.len) return null;
        self.used += 1;
        self.flows[i] = .{ .client = .{
            .target = target,
            .port = request.remote,
            .local = request.local,
            .buffers = &self.buffers[i],
        } };
        return &self.flows[i];
    }

    fn send(self: *PassiveTest, remote: u16, flags: u8, next: u32) usize {
        var rx: Frame = undefined;
        _ = peerTcp(&rx, &router, &self.stack, 2222, if (flags == 2) 10 else 11, next, flags, "");
        put16(rx[34..], remote);
        put16(rx[50..], 0);
        const len = router.tcpFrame(self.stack.mac, router.address, self.stack.address, 20, &rx);
        return self.stack.receive(rx[0..len], 1, &self.tx);
    }
};

test "listener limits half-open and ready peers and accepts in completion order" {
    var sim = PassiveTest{};
    sim.stack.allocate_flow = PassiveTest.allocate;
    var server: TcpListener = undefined;
    try sim.stack.bindTcp(&server, .{ .ip = 0, .port = 2222 }, 0);
    try testing.expectEqual(60, sim.send(80, 2, 0));
    try testing.expectEqual(0x14, sim.tx[47]);
    try testing.expectEqual(0, sim.used);
    server.listen(2);
    try testing.expectEqual(60, sim.send(80, 2, 0));
    try testing.expectEqual(0x12, sim.tx[47]);
    try testing.expectEqual(0, transportChecksum(client.address, router.address, 6, sim.tx[34..58]));
    try testing.expectEqual(60, sim.send(80, 2, 0));
    try testing.expectEqual(60, sim.send(81, 2, 0));
    try testing.expectEqual(0, sim.send(82, 2, 0));
    try testing.expectEqual(2, sim.used);
    try testing.expectEqual(2, server.pending);
    try testing.expectEqual(0, server.count);
    _ = sim.send(81, 0x10, sim.flows[1].client.snd);
    _ = sim.send(80, 0x10, sim.flows[0].client.snd);
    _ = sim.send(81, 0x10, sim.flows[1].client.snd);
    try testing.expectEqual(2, server.count);
    try testing.expectEqual(81, server.ready[0].client.port);
    try testing.expectEqual(0, sim.send(82, 2, 0));
    server.unlink(server.ready[0]);
    try testing.expectEqual(1, server.pending);
    try testing.expectEqual(80, server.ready[0].client.port);
    try testing.expectEqual(60, sim.send(82, 2, 0));
    server.release();
    try testing.expectEqual(60, sim.send(83, 2, 0));
    try testing.expectEqual(0x14, sim.tx[47]);
    sim.stack.detachTcp(&sim.flows[2], 5);
    sim.stack.detachTcp(&sim.flows[0], 6);
    try testing.expectEqual(0, server.pending);
    try testing.expectEqual(1, sim.stack.tcpCount());
    try testing.expect(sim.flows[1].listener == null);
}

test "expired passive handshake releases its queue slot and bound ports stay exclusive" {
    var sim = PassiveTest{};
    sim.stack.allocate_flow = PassiveTest.allocate;
    var server: TcpListener = undefined;
    var other: TcpListener = undefined;
    try sim.stack.bindTcp(&server, .{ .ip = client.address, .port = 2222 }, 0);
    try testing.expectError(error.AddressInUse, sim.stack.bindTcp(&other, .{ .ip = 0, .port = 2222 }, 0));
    try sim.stack.bindTcp(&other, .{ .ip = 0, .port = 49152 }, 0);
    try testing.expectEqual(49153, sim.stack.freeTcpPort(0));
    server.listen(1);
    try testing.expectEqual(60, sim.send(80, 2, 0));
    const flow = &sim.flows[0];
    try testing.expectEqual(.syn_received, flow.state());
    for ([_]u64{ 1_000_001, 3_000_001 }) |now| {
        try testing.expectEqual(60, sim.stack.tickTcp(flow, now, &sim.tx));
        try testing.expectEqual(0x12, sim.tx[47]);
    }
    _ = sim.stack.tickTcp(flow, 7_000_001, &sim.tx);
    try testing.expectEqual(error.TimedOut, flow.client.failed.?);
    sim.stack.detachTcp(flow, 7_000_002);
    try testing.expectEqual(0, server.pending);
    try testing.expectEqual(60, sim.send(81, 2, 0));
    _ = sim.send(81, 0x10, sim.flows[1].client.snd);
    _ = sim.send(81, 0x04, 0);
    try testing.expectEqual(error.ConnectionReset, sim.flows[1].client.failed.?);
    sim.stack.detachTcp(&sim.flows[1], 7_000_003);
    try testing.expectEqual(0, server.count);
    try testing.expectEqual(0, server.pending);
}

test "nonblocking UDP resolves ARP without queuing or duplicating payload" {
    var a = client;
    var b = router;
    var x: Frame = undefined;
    var y: Frame = undefined;
    const peer: udp.Address = .{ .ip = b.address, .port = 53 };
    const ep = try a.ports.bind(testing.allocator, .{ .ip = 0, .port = 0 }, a.address, 0);
    defer {
        ep.release();
        a.ports.reap(testing.allocator);
    }
    try testing.expectEqual(60, (try a.beginDatagram(ep, peer, "discard", .{}, true, 0, &x)).arp);
    try testing.expect(!ep.writable(1) and ep.writable(1_000_000));
    try testing.expect(a.pending == null);
    try testing.expectError(error.WouldBlock, a.beginDatagram(ep, peer, "again", .{}, true, 2, &x));
    try testing.expectEqual(60, b.receive(x[0..60], 3, &y));
    try testing.expectEqual(0, a.receive(y[0..60], 4, &x));
    try testing.expect(ep.writable(4));
    try testing.expectEqual(60, (try a.beginDatagram(ep, peer, "send", .{}, true, 5, &x)).packet);
    try testing.expectEqualStrings("send", x[42..46]);
    try testing.expect(a.pending == null);
}

test "UDP errors require an intact ICMP quote and a matching connected datagram" {
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    const peer = udp.Address{ .ip = b.address, .port = 53535 };
    const ep = try a.ports.bind(testing.allocator, .{ .ip = 0, .port = 0 }, a.address, 0);
    defer {
        ep.release();
        a.ports.reap(testing.allocator);
    }
    try a.validatePeer(peer);
    try testing.expectError(error.InvalidAddress, a.validatePeer(.{ .ip = b.address, .port = 0 }));
    try ep.setPeer(peer);
    a.neighbor = .{ .ip = b.address, .mac = b.mac, .learned_us = 0 };
    _ = try a.beginDatagram(ep, peer, "probe", .{}, false, 1, &tx);
    b.header(a.mac, b.address, a.address, 1, 36, .{}, &rx);
    const icmp = rx[34..70];
    @memset(icmp[0..8], 0);
    icmp[0] = 3;
    icmp[1] = 3;
    @memcpy(icmp[8..], tx[14..42]);
    for ([_]usize{ 9, 29, 31, 35 }) |index| {
        icmp[index] ^= 1;
        put16(icmp[2..], 0);
        put16(icmp[2..], checksum(icmp));
        _ = a.receive(rx[0..70], 2, &tx);
        try testing.expect(!ep.refused);
        icmp[index] ^= 1;
    }
    put16(icmp[2..], 0);
    put16(icmp[2..], checksum(icmp));
    _ = a.receive(rx[0..70], 3, &tx);
    try testing.expect(ep.takeRefusal());
    _ = a.receive(rx[0..70], 4, &tx);
    try testing.expect(!ep.takeRefusal());
}

test "local echo works without a lease and wire ingress cannot impersonate loopback" {
    var stack = Stack{ .mac = client.mac };
    var tx: Frame = undefined;
    var scratch: Frame = undefined;
    for ([_]u32{ native.loopback_address, 0x7f010203, 0x7ffffffe }) |alias| {
        const len = try stack.begin(alias, 14, &tx);
        try testing.expectEqual(native.loopback_address, get32(tx[26..]));
        try testing.expectEqual(alias, get32(tx[30..]));
        @memcpy(tx[6..12], &router.mac);
        try testing.expectEqual(0, stack.receive(tx[0..len], 16, &scratch));
        try testing.expect(stack.result() == null);
        try testing.expect(stack.dispatchLocal(&tx, len, &scratch, 17));
        try testing.expectEqual(3, stack.result().?);
        stack.finish();
    }
    try testing.expectEqual(6, stack.loopback.icmp);
    try testing.expectEqual(216, stack.loopback.bytes);
    try testing.expectEqual(0, stack.loopback.dropped);

    stack.address = client.address;
    stack.mask = client.mask;
    const len = try stack.begin(stack.address, 40, &tx);
    try testing.expect(stack.dispatchLocal(&tx, len, &scratch, 41));
    try testing.expectEqual(1, stack.result().?);
    stack.finish();
    const arp = try stack.begin(router.address, 41, &tx);
    try testing.expect(!stack.dispatchLocal(&tx, arp, &scratch, 42));
    try testing.expectEqual(0x0806, get16(tx[12..]));
    stack.finish();
}

test "loopback UDP keeps aliases distinct and generates correlated port refusals" {
    var a = client;
    const first = udp.Address{ .ip = 0x7f020304, .port = 49300 };
    const second = udp.Address{ .ip = 0x7f000001, .port = 49300 };
    const ep = try a.ports.bind(testing.allocator, first, a.address, 0);
    defer {
        ep.release();
        a.ports.reap(testing.allocator);
    }
    const peer = try a.ports.bind(testing.allocator, second, a.address, 0);
    defer {
        peer.release();
        a.ports.reap(testing.allocator);
    }
    try testing.expectError(error.AddressInUse, a.ports.bind(testing.allocator, .{ .ip = 0, .port = first.port }, a.address, 0));
    try ep.setPeer(second);
    try peer.setPeer(first);
    var tx: Frame = undefined;
    var scratch: Frame = undefined;
    const external = udp.Address{ .ip = router.address, .port = 2222 };
    try testing.expectError(error.AddressNotAvailable, a.beginDatagram(ep, external, "", .{}, false, 0, &tx));
    try testing.expectError(error.NoDevice, a.beginDatagram(ep, second, "", .{ .ifindex = native.ethernet_index }, false, 0, &tx));
    _ = try a.begin(router.address, 10, &tx);
    for (0..5) |i| {
        const action = try a.beginDatagram(ep, second, "local", .{ .ttl = 28, .tos = 4 }, true, 11 + i, &tx);
        try testing.expect(a.dispatchLocal(&tx, action.packet, &scratch, 12 + i));
        try testing.expect(!ep.refused);
    }
    try testing.expectEqual(4, peer.count);
    try testing.expectEqual(1, peer.overflows);
    const packet = peer.peek().?;
    try testing.expectEqual(first, packet.source);
    try testing.expectEqual(second.ip, packet.metadata.destination);
    try testing.expectEqual(native.loopback_index, packet.metadata.ifindex);
    try testing.expectEqual(28, packet.metadata.ttl);
    try testing.expectEqualStrings("local", packet.data[0..packet.len]);
    try testing.expectEqual(router.address, a.pending.?.target);
    peer.release();
    const closed = try a.beginDatagram(ep, second, "", .{}, false, 17, &tx);
    try testing.expect(a.dispatchLocal(&tx, closed.packet, &scratch, 18));
    try testing.expect(ep.takeRefusal());
    try testing.expect(!ep.takeRefusal());
    try testing.expectEqual(6, a.loopback.udp);
    try testing.expectEqual(1, a.loopback.icmp);
    a.finish();
}

test "local TCP delivers handshake, payload and FIN over a lease change" {
    var sim = PassiveTest{};
    const a = &sim.stack;
    a.allocate_flow = PassiveTest.allocate;
    const alias = udp.Address{ .ip = 0x7f000002, .port = 2345 };
    var listener: TcpListener = undefined;
    var other: TcpListener = undefined;
    var wildcard: TcpListener = undefined;
    try a.bindTcp(&listener, alias, 1);
    try a.bindTcp(&other, .{ .ip = a.address, .port = alias.port }, 1);
    try testing.expectError(error.AddressInUse, a.bindTcp(&wildcard, .{ .ip = 0, .port = alias.port }, 1));
    listener.listen(2);
    other.listen(2);
    var scratch: Frame = undefined;
    var buffers: tcp.Buffers = undefined;
    var flow = TcpFlow{ .client = .{ .target = alias.ip, .port = alias.port, .local = 0, .buffers = &buffers } };
    const syn = try a.beginTcp(&flow, 1, &sim.tx);
    try testing.expect(a.dispatchLocal(&sim.tx, syn, &scratch, 2));
    try testing.expect(flow.client.connected);
    try testing.expectEqual(3, a.loopback.tcp);
    try testing.expectEqual(0, other.count);
    try testing.expectEqual(1, listener.count);
    const child = listener.ready[0];
    listener.unlink(child);
    try testing.expectEqual(alias.ip, child.source);
    try testing.expectEqual(native.loopback_address, child.client.target);
    a.applyLease(10);
    try testing.expectEqual(0, a.address);
    try testing.expect(flow.client.failed == null and child.client.failed == null);
    const n = flow.client.write("hello", 3, sim.tx[34..]);
    try testing.expect(a.dispatchLocal(&sim.tx, a.wrapTcp(&flow, n, &sim.tx), &scratch, 4));
    try testing.expectEqualStrings("hello", child.client.readable());
    try testing.expect(!flow.client.outstanding());
    const fin = flow.client.shutdown(5, sim.tx[34..]);
    try testing.expect(a.dispatchLocal(&sim.tx, a.wrapTcp(&flow, fin, &sim.tx), &scratch, 6));
    try testing.expect(child.client.peer_fin);
    try testing.expectEqual(0, a.loopback.dropped);
}

test "valid wire checksums cannot import loopback traffic or export a loopback source" {
    var a = client;
    var b = router;
    var rx: Frame = undefined;
    var tx: Frame = undefined;
    var ep = udp.Endpoint{ .local = .{ .ip = 0, .port = 3050 } };
    a.ports.slots[0] = &ep;
    const local = native.loopback_address;
    for ([_][2]u32{ .{ local, a.address }, .{ b.address, local }, .{ a.address, a.address } }) |pair| {
        const len = b.udpFrame(a.mac, pair[0], pair[1], 4001, 3050, 0, .{}, &rx);
        try testing.expectEqual(0, a.receive(rx[0..len], 11, &tx));
        try testing.expect(ep.peek() == null);
    }
    const real = b.udpFrame(a.mac, b.address, a.address, 4001, 3050, 0, .{}, &rx);
    try testing.expectEqual(0, a.receive(rx[0..real], 12, &tx));
    try testing.expectEqual(native.ethernet_index, ep.peek().?.metadata.ifindex);
    const invalid = a.udpFrame(b.mac, local, b.address, 3050, 4001, 0, .{}, &tx);
    try testing.expect(a.dispatchLocal(&tx, invalid, &rx, 13));
    try testing.expectEqual(1, a.loopback.dropped);
    try testing.expectEqual(0, a.loopback.packets);
}

test "connected wildcard UDP checks the selected destination and ICMP quote source" {
    var a = client;
    var ep = udp.Endpoint{ .local = .{ .ip = 0, .port = 3001 } };
    a.ports.slots[0] = &ep;
    const alternate = udp.Address{ .ip = 0x7f000002, .port = 3001 };
    for ([_]u32{ a.address, 0x7f000003 }) |source| {
        const peer = udp.Address{ .ip = source, .port = 3002 };
        try ep.setPeer(peer);
        const selected = ep.localAddress(a.address);
        var metadata = udp.Metadata{ .destination = alternate.ip, .arrival_us = 1, .ttl = 2, .tos = 0 };
        try testing.expect(!a.ports.deliver(a.address, alternate.port, peer, metadata, "other"));
        try testing.expectEqual(0, ep.count);
        metadata.destination = selected.ip;
        try testing.expect(a.ports.deliver(a.address, selected.port, peer, metadata, "ours"));
        try testing.expectEqual(1, ep.count);
        ep.pop();
        a.ports.noteSend(ep.generation, peer, selected, @splat(2));
        a.ports.refuse(peer, alternate, @splat(2));
        try testing.expect(!ep.takeRefusal());
        a.ports.refuse(peer, selected, @splat(2));
        try testing.expect(ep.takeRefusal());
    }
}

test "multicast fan-out separates group aliases and queue overflow" {
    const group = udp.Address{ .ip = 0xef010203, .port = 4401 };
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var first = udp.Endpoint{ .local = group, .settings = .{ .all = false } };
    var second = udp.Endpoint{ .local = .{ .ip = 0, .port = group.port } };
    var third = udp.Endpoint{ .local = .{ .ip = 0, .port = group.port }, .settings = .{ .all = false } };
    a.ports.slots[0] = &first;
    a.ports.slots[1] = &second;
    a.ports.slots[2] = &third;
    try first.memberships.join(group.ip, 1);
    try third.memberships.join(group.ip, 2);
    var sender = udp.Endpoint{ .local = .{ .ip = 0, .port = 5500 } };
    const action = try b.beginDatagram(&sender, group, "packet", .{ .tos = 48 }, true, 1, &tx);
    try testing.expectEqual(groups.mac(group.ip), tx[0..6].*);
    try testing.expectEqual(1, tx[22]);
    try testing.expectEqual(0, udpChecksum(b.address, group.ip, tx[34..48]));
    for (0..6) |i| {
        try testing.expectEqual(0, a.receive(tx[0..action.packet], 2 + i, &rx));
        const packet = second.peek().?;
        try testing.expectEqual(group.ip, packet.metadata.destination);
        try testing.expectEqual(a.address, packet.metadata.local_ip);
        try testing.expectEqual(48, packet.metadata.tos);
        try testing.expectEqualStrings("packet", packet.data[0..packet.len]);
        second.pop();
    }
    try testing.expectEqual(0, third.count);
    try testing.expectEqual(4, first.count);
    try testing.expectEqual(2, first.overflows);
    try testing.expectEqual(10, a.group_stats.delivered);
    try testing.expectEqual(2, a.group_stats.dropped);
    tx[5] ^= 1;
    _ = a.receive(tx[0..action.packet], 10, &rx);
    tx[5] ^= 1;
    tx[42] ^= 1;
    _ = a.receive(tx[0..action.packet], 11, &rx);
    try testing.expectEqual(6, a.group_stats.multicast_rx);
    const collision = udp.Address{ .ip = group.ip ^ 0x00800000, .port = group.port };
    const wrong = try b.beginDatagram(&sender, collision, "alias", .{}, false, 11, &tx);
    try testing.expectEqual(groups.mac(group.ip), tx[0..6].*);
    _ = a.receive(tx[0..wrong.packet], 12, &rx);
    try testing.expectEqual(0, second.count);
    first.release();
    const left = try b.beginDatagram(&sender, group, "no members", .{}, true, 15, &tx);
    _ = a.receive(tx[0..left.packet], 16, &rx);
    try testing.expectEqual(0, second.count);
}

test "limited and directed broadcast require permission and bypass ARP" {
    var a = client;
    var b = router;
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    var sender = udp.Endpoint{ .local = .{ .ip = 0, .port = 2701 } };
    var receiver = udp.Endpoint{ .local = .{ .ip = 0, .port = 2702 } };
    a.ports.slots[0] = &receiver;
    for ([_]u32{ 0xffffffff, a.address | ~a.mask }) |address| {
        const dest = udp.Address{ .ip = address, .port = receiver.local.port };
        sender.settings.broadcast_allowed = false;
        try testing.expectError(error.PermissionDenied, b.beginDatagram(&sender, dest, "x", .{}, false, 1, &tx));
        sender.settings.broadcast_allowed = true;
        const len = (try b.beginDatagram(&sender, dest, "ok", .{}, true, 1, &tx)).packet;
        try testing.expectEqual(broadcast, tx[0..6].*);
        try testing.expect(b.pending == null and b.neighbor == null);
        try testing.expectEqual(0, a.receive(tx[0..len], 2, &rx));
        try testing.expectEqual(address, receiver.peek().?.metadata.destination);
        receiver.pop();
    }
    const wrong = b.udpFrame(broadcast, b.address, 0x0a0003ff, 2701, 2702, 0, .{}, &tx);
    _ = a.receive(tx[0..wrong], 3, &rx);
    try testing.expect(receiver.peek() == null);
    try testing.expectEqual(2, a.group_stats.broadcast_rx);
    try testing.expectEqual(2, b.group_stats.broadcast_tx);
}
