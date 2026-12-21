//! Layer 3 IPv6 endpoint for Ethernet and host-local traffic. The interface
//! mutex protects all state and packet buffers. Timer and receive paths never
//! allocate or keep a pointer into a frame owned by another caller.
const std = @import("std");
const mem = std.mem;
const native = @import("../../abi/native.zig");
const device = @import("../../drivers/net/device.zig");
const Address = @import("../../abi/ipv6.zig").Address;
const Mac = device.Mac;
const Frame = device.Frame;
const autoconf = @import("autoconf.zig");
const neighbor = @import("neighbor.zig");
const streams = @import("tcp_table.zig");
const udp = @import("udp6.zig");
const wire = @import("ipv6_wire.zig");
const get16 = wire.get16;
const put16 = wire.put16;
const start = wire.start;
const icmp = 58;
const echo_id = 0xca7e;
const lo = native.loopback_index;

/// A send either completes immediately or waits for a shared neighbor lookup.
pub const Send = union(enum) { packet: usize, pending: Address };

/// One retained ping operation. Only the initiating thread clears this slot.
pub const Echo = struct {
    src: Address,
    dst: Address,
    sent: u64,
    elapsed: ?u64 = null,
};

/// Source and destination selected before resolving a next hop.
pub const Path = struct {
    src: Address,
    dst: Address,
    index: u32,
    local: bool,
    next: Address,
};

fn finishIcmp(out: *Frame, mac: Mac, target: Mac, src: Address, dst: Address, hops: u8, size: usize) usize {
    const body = out[start..][0..size];
    put16(body[2..], 0);
    put16(body[2..], wire.checksum(src, dst, icmp, body));
    return wire.header(out, mac, target, src, dst, icmp, hops, 0, size);
}

fn option(out: *[8]u8, kind: u8, mac: Mac) void {
    out[0] = kind;
    out[1] = 1;
    out[2..8].* = mac;
}

/// One interface and independent IPv6 UDP port space.
pub const Stack = struct {
    config: autoconf.Config = .{},
    memberships: @import("mld.zig").Host = .{},
    ports: *udp.Table,
    connections: *streams.Table,
    stats: udp.Statistics = .{},
    ping: ?Echo = null,
    sequence: u16 = 0,
    error_credit: u64 = 1_000_000,
    error_time: u64 = 0,

    // Bound wire ICMPv6 errors to a burst of eight with one new credit
    // every 125 ms. Local socket errors must not consume the link budget.
    fn allowError(self: *Stack, now: u64) bool {
        self.error_credit = @min(1_000_000, self.error_credit +| (now -| self.error_time));
        self.error_time = now;
        if (self.error_credit < 125_000) return false;
        self.error_credit -= 125_000;
        return true;
    }

    fn changed(self: *const Stack, key: *const anyopaque) void {
        if (self.ports.notify) |notify| notify(key);
    }

    /// Notify blocked calls on a device error or address transition.
    pub fn wakeAll(self: *const Stack) void {
        self.changed(self);
        self.changed(&self.ping);
        self.connections.wakeAll();
        for (self.ports.slots) |slot| {
            if (slot) |ep| self.changed(ep);
        }
    }

    /// Capture all counters without exporting kernel addresses.
    pub fn snapshot(self: *const Stack) native.Ipv6Info {
        var info = self.config.info;
        for (self.config.cache.entries) |entry| {
            if (entry.state != .empty) info.neighbor_count += 1;
        }
        info.udp_rx +%= self.stats.delivered;
        info.udp_drops +%= self.stats.dropped;
        return info;
    }

    /// Bound and subscribed IPv6 sockets, including unnumbered listeners.
    pub fn endpoints(self: *const Stack, out: []native.Udp6Info) usize {
        var count: usize = 0;
        for (self.ports.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.dropped.load(.acquire)) continue;
            if (count == out.len) break;
            const local = ep.localAddress(&self.config);
            const peer = ep.peer orelse udp.Address{};
            out[count] = .{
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

    /// Capture live flows and passive queues without borrowing any buffers.
    pub fn tcpInfo(self: *const Stack, records: []native.Tcp6Info) usize {
        var used: usize = 0;
        for (self.connections.flows) |entry| {
            const flow = entry orelse continue;
            if (!flow.visible()) continue;
            if (used == records.len) return used;
            const c = &flow.client;
            records[used] = .{
                .local = flow.source.v6,
                .peer = flow.target.v6,
                .port = c.local,
                .peer_port = c.port,
                .rx_bytes = @intCast(c.buffered),
                .tx_bytes = flow.unacked(),
                .retries = c.retries,
                .peer_window = c.peer_window,
                .state = flow.state(),
                .acked = c.acked,
                .received = c.received,
                .srtt_us = @intCast(c.srtt),
                .rto_us = @intCast(c.rto),
                .cwnd = @intCast(c.cwnd),
                .peak_flight = @intCast(c.peak_flight),
                .threshold = @intCast(c.threshold),
                .sparse = @intCast(c.sparse),
                .retransmits = c.retransmits,
                .reordered = c.reordered,
                .probes = c.probes,
                .peer_mss = c.peer_mss,
                .receive_window = @intCast(tcp.receive_window - c.buffered),
            };
            used += 1;
        }
        for (self.connections.bindings) |entry| {
            const listener = entry orelse continue;
            if (listener.backlog == 0 or listener.dropped.load(.acquire)) continue;
            if (used == records.len) break;
            records[used] = .{
                .local = listener.local.ip.v6,
                .port = listener.local.port,
                .state = .listen,
                .rx_bytes = @intCast(listener.count),
                .tx_bytes = @intCast(listener.backlog),
                .pending = @intCast(listener.pending),
            };
            used += 1;
        }
        return used;
    }

    fn tcpFrame(self: *const Stack, mac: Mac, src: Address, dst: Address, size: usize, out: *Frame) usize {
        if (size == 0) return 0;
        const segment = out[start..][0..size];
        put16(segment[16..], wire.checksum(src, dst, 6, segment));
        return wire.header(out, self.config.mac, mac, src, dst, 6, self.config.info.hops, 0, size);
    }

    /// Wrap a segment in the addresses pinned by the immutable stream tuple.
    pub fn wrapTcp(self: *const Stack, flow: *const streams.Flow, size: usize, out: *Frame) usize {
        if (size == 0 or !self.config.owns(flow.source.v6)) return 0;
        return self.tcpFrame(flow.mac.?, flow.source.v6, flow.target.v6, size, out);
    }

    fn mss(self: *const Stack, local: bool) u16 {
        return if (local) 1440 else self.config.info.mtu - 60;
    }

    /// A new socket can bind a wildcard, loopback or an assigned unicast.
    pub fn bindTcp(self: *Stack, listener: *streams.Listener, address: streams.Address, now: u64) !void {
        if (!address.ip.v6.isAny() and !self.config.owns(address.ip.v6)) return error.AddressNotAvailable;
        try self.connections.bind(listener, address, now);
    }

    /// Publish the active open before a SYN can return through loopback.
    /// An unresolved route waits on the same cache as other transports.
    pub fn beginTcp(self: *Stack, flow: *streams.Flow, now: u64, out: *Frame) !usize {
        const target = flow.target.v6;
        if (target.isMulticast() or target.isAny() or flow.client.port == 0) return error.InvalidAddress;
        const route = try self.path(flow.source.v6, target, 0);
        flow.source = .{ .v6 = route.src };
        flow.hop = .{ .v6 = route.next };
        flow.client.setMss(self.mss(route.local), 1220);
        flow.link = self.config.index;
        try self.connections.attach(flow, route.local, now);
        errdefer self.connections.detach(flow, now);
        flow.mac = try self.macFor(route, now);
        if (flow.mac != null) return self.wrapTcp(flow, flow.start(now, out), out);
        flow.client.deadline = now +| 4_000_000;
        return 0;
    }

    /// A failed or expired source must not send again. Never let a new
    /// advertisement increase an already negotiated send segment size.
    fn refreshTcp(self: *Stack) void {
        for (self.connections.flows) |entry| {
            const flow = entry orelse continue;
            if (flow.link != self.config.index or flow.client.failed != null) continue;
            if (!self.config.owns(flow.source.v6)) {
                flow.client.failed = error.AddressNotAvailable;
                self.changed(flow);
            } else {
                const limit = self.mss(self.config.owns(flow.target.v6));
                if (limit < flow.client.local_mss) flow.client.setMss(limit, 1220);
            }
        }
    }

    /// Service delayed SYNs and retransmission deadlines under the NIC lock.
    pub fn tickTcp(self: *Stack, flow: *streams.Flow, now: u64, out: *Frame) usize {
        const stream = &flow.client;
        if (stream.failed != null) return 0;
        defer if (stream.failed != null) self.changed(flow);
        if (flow.mac == null) {
            if (now >= stream.deadline) {
                stream.failed = error.TimedOut;
                return 0;
            }
            const next = self.config.nextHop(flow.target.v6) catch {
                stream.failed = error.NetworkUnreachable;
                return 0;
            };
            flow.hop = .{ .v6 = next };
            flow.mac = self.config.cache.resolve(next, now) catch {
                stream.failed = error.HostUnreachable;
                return 0;
            } orelse return 0;
            return self.wrapTcp(flow, flow.start(now, out), out);
        }
        return self.wrapTcp(flow, stream.tick(now, flow.segment(out)), out);
    }

    noinline fn tcpPacket(self: *Stack, mac: Mac, packet: wire.Packet, local: bool, now: u64, out: *Frame) usize {
        if (packet.dst.isMulticast() or packet.body.len < 20) return self.drop();
        const n = self.connections.receive(self.config.index, mac, .{ .v6 = packet.src }, .{ .v6 = packet.dst }, packet.body, now, out[start..], self.mss(local));
        return self.tcpFrame(mac, packet.dst, packet.src, n, out);
    }

    fn completeLookups(self: *Stack) void {
        for (self.ports.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.resolving_link != self.config.index) continue;
            const target = ep.resolving orelse continue;
            if (self.config.cache.waiting(target)) continue;
            ep.resolving = null;
            self.changed(ep);
        }
    }

    fn resolved(self: *Stack) void {
        self.completeLookups();
        self.changed(&self.config.cache);
    }

    fn solicit(self: *Stack, address: Address, probe: ?Mac, detect: bool, out: *Frame) usize {
        const src = if (detect) Address.any else if (address.isLinkLocal()) self.config.info.link else self.config.source(.any, address, self.config.index) catch self.config.info.link;
        const dst = if (probe == null) address.solicitedNode() else address;
        const target = probe orelse neighbor.multicastMac(dst);
        const message = out[start..][0..32];
        @memset(message, 0);
        message[0] = 135;
        message[8..24].* = address.bytes;
        if (!detect) option(message[24..32], 1, self.config.mac);
        self.config.info.solicitations +%= 1;
        return finishIcmp(out, self.config.mac, target, src, dst, 255, if (detect) 24 else 32);
    }

    /// Emit a bounded discovery action. Address expiry wakes route waiters
    /// even if it does not require sending a packet.
    pub fn tick(self: *Stack, now: u64, out: *Frame) usize {
        const info = &self.config.info;
        if (info.link_state == .tentative and !self.memberships.seeded) {
            // Subscribe before the first DAD probe on a snooping switch.
            const report = self.memberships.tick(&self.config, self.ports, now, out);
            if (report != 0) return report;
        }
        const link_state = info.link_state;
        const global_state = info.global_state;
        const router = info.router;
        const action = self.config.tick(now);
        if (link_state != info.link_state or global_state != info.global_state or !info.router.eql(router)) {
            self.refreshTcp();
            self.wakeAll();
        }
        self.completeLookups();
        switch (action orelse return self.memberships.tick(&self.config, self.ports, now, out)) {
            .detect => |target| return self.solicit(target, null, true, out),
            .resolve => |request| return self.solicit(request.target, request.mac, false, out),
            .solicit_router => {
                const message = out[start..][0..16];
                @memset(message, 0);
                message[0] = 133;
                option(message[8..16], 1, self.config.mac);
                info.solicitations +%= 1;
                return finishIcmp(out, self.config.mac, neighbor.multicastMac(.all_routers), info.link, .all_routers, 255, 16);
            },
        }
    }

    /// Route local unicast internally even when it names an assigned
    /// Ethernet address. Multicast uses its requested interface.
    pub fn path(self: *const Stack, bound: Address, dest: Address, index: u32) !Path {
        const src = try self.config.source(bound, dest, index);
        const local = self.config.owns(dest) or (dest.isMulticast() and src.isLoopback());
        return .{
            .src = src,
            .dst = dest,
            .index = if (local) lo else self.config.index,
            .local = local,
            .next = if (local) dest else try self.config.nextHop(dest),
        };
    }

    fn macFor(self: *Stack, route: Path, now: u64) !?Mac {
        if (route.local) return self.config.mac;
        return self.config.cache.resolve(route.next, now);
    }

    /// Build an echo request or register a neighbor resolution attempt.
    pub fn beginEcho(self: *Stack, dest: Address, index: u32, now: u64, out: *Frame) !Send {
        if (self.ping != null) return error.Busy;
        if (dest.isAny() or dest.isMulticast()) return error.InvalidAddress;
        const route = try self.path(.any, dest, index);
        const mac = (try self.macFor(route, now)) orelse return .{ .pending = route.next };
        const msg = out[start..][0..16];
        self.sequence +%= 1;
        self.ping = .{ .src = route.src, .dst = route.dst, .sent = now };
        msg[0] = 128;
        msg[1] = 0;
        put16(msg[4..], echo_id);
        put16(msg[6..], self.sequence);
        mem.writeInt(u64, msg[8..16], now, .big);
        self.config.info.echo_requests +%= 1;
        return .{ .packet = finishIcmp(out, self.config.mac, mac, route.src, route.dst, self.config.info.hops, 16) };
    }

    /// Validate source and zone conflicts before publishing a peer change.
    pub fn datagramPath(self: *const Stack, local: udp.Address, peer: udp.Address, settings: udp.Settings, options: udp.Transmit) !Path {
        if (peer.port == 0) return error.InvalidArgument;
        const index = try udp.selectIndex(peer, options, settings, if (self.config.info.link_state == .preferred) self.config.index else 0);
        const normalized = try peer.normalize(if (index != 0) index else local.scope);
        const bound = if (local.ip.isMulticast()) Address.any else local.ip;
        if (!udp.overlaps(bound, options.source)) return error.AddressNotAvailable;
        const src = if (options.source.isAny()) bound else options.source;
        if (normalized.scope != 0 and local.scope != 0 and normalized.scope != local.scope) return error.InvalidArgument;
        return self.path(src, normalized.ip, if (index != 0) index else normalized.scope);
    }

    /// Serialize a complete packet after resolution. A pending result has
    /// retained no caller bytes, so nonblocking sends can safely retry.
    pub fn beginDatagram(self: *Stack, ep: *udp.Endpoint, peer: udp.Address, bytes: []const u8, options: udp.Transmit, now: u64, out: *Frame) !Send {
        const route = try self.datagramPath(ep.local, peer, ep.settings, options);
        if (bytes.len > native.udp6_max_payload or (!route.local and bytes.len + 48 > self.config.info.mtu))
            return error.MessageTooLarge;
        const mac = (try self.macFor(route, now)) orelse {
            ep.resolving = route.next;
            ep.resolving_link = self.config.index;
            ep.retry_us = now +| 4 * self.config.cache.retransmit;
            return .{ .pending = route.next };
        };
        ep.resolving = null;
        const group = route.dst.isMulticast();
        const hops = options.hops orelse if (group) ep.settings.hops else options.unicast_hops orelse self.config.info.hops;
        const info = &self.config.info;
        info.udp_tx +%= 1;
        if (group) {
            if (ep.settings.loop) {
                info.local +%= 1;
                self.ports.fanout(peer.port, .{ .ip = route.src, .port = ep.local.port, .scope = if (route.src.scoped()) route.index else 0 }, .{
                    .destination = peer.ip,
                    .ifindex = @intCast(route.index),
                    .arrival_us = now,
                    .hops = hops,
                    .traffic = options.traffic,
                }, bytes, &self.stats);
            }
            if (route.local or hops == 0) return .{ .packet = 0 };
        }
        const body = out[start..][0 .. 8 + bytes.len];
        put16(body, ep.local.port);
        put16(body[2..], peer.port);
        put16(body[4..], @intCast(body.len));
        put16(body[6..], 0);
        @memcpy(body[8..], bytes);
        const sum = wire.checksum(route.src, route.dst, 17, body);
        put16(body[6..], if (sum == 0) 0xffff else sum);
        if (!group) self.ports.noteSend(self.config.index, ep.generation, peer, .{ .ip = route.src, .port = ep.local.port }, body[0..8].*);
        return .{ .packet = wire.header(out, self.config.mac, mac, route.src, route.dst, 17, hops, options.traffic, body.len) };
    }

    /// Consume local traffic without entering the driver or taking the
    /// interface lock recursively. Replies alternate between the two frames.
    pub fn dispatchLocal(self: *Stack, tx: *Frame, length: usize, scratch: *Frame, now: u64) bool {
        if (length < start or get16(tx[12..]) != 0x86dd) return false;
        const dest = Address{ .bytes = tx[38..54].* };
        if (!self.config.owns(dest)) return false;
        var current = tx;
        var reply = scratch;
        var size = length;
        for (0..16) |_| {
            const packet = wire.Packet.parse(current[14..size]) orelse break;
            if (!self.config.owns(packet.dst) or !self.config.owns(packet.src)) break;
            self.config.info.local +%= 1;
            size = self.input(self.config.mac, packet, current[14..size], true, now, reply);
            if (size == 0) return true;
            std.mem.swap(*Frame, &current, &reply);
        }
        self.config.info.dropped +%= 1;
        return true;
    }

    fn drop(self: *Stack) usize {
        self.config.info.dropped +%= 1;
        return 0;
    }

    /// Validate link-layer destinations first. A peer cannot inject ::1,
    /// IPv4-mapped addresses or traffic claiming one of our assigned sources.
    pub fn receive(self: *Stack, frame: []const u8, now: u64, out: *Frame) usize {
        self.config.info.rx +%= 1;
        if (frame.len < start or frame.len > out.len or get16(frame[12..]) != 0x86dd) return self.drop();
        const mac = frame[6..12].*;
        if (!neighbor.usable(mac) or mem.eql(u8, &mac, &self.config.mac)) return self.drop();
        const packet = wire.Packet.parse(frame[14..]) orelse return self.drop();
        if (packet.dst.isAny() or packet.dst.isLoopback() or packet.dst.mapped() != null or
            packet.src.isMulticast() or packet.src.mapped() != null or self.config.owns(packet.src)) return self.drop();
        const group = packet.dst.isMulticast();
        const target = if (group) neighbor.multicastMac(packet.dst) else self.config.mac;
        if (!mem.eql(u8, frame[0..6], &target)) return self.drop();
        if (group) {
            if (packet.dst.bytes[1] & 15 < 2 or packet.dst.bytes[1] & 15 == 15) return self.drop();
            if (!self.config.solicited(packet.dst) and !self.ports.joined(packet.dst, @intCast(self.config.index))) return self.drop();
        } else if (!self.config.owns(packet.dst)) return self.drop();
        if (packet.src.isAny() and !(packet.proto == icmp and packet.body.len >= 24 and packet.body[0] == 135))
            return self.drop();
        const total = 40 + get16(frame[18..]);
        return self.input(mac, packet, frame[14..][0..total], false, now, out);
    }

    noinline fn input(self: *Stack, mac: Mac, packet: wire.Packet, ip: []const u8, local: bool, now: u64, out: *Frame) usize {
        if (packet.body.len < 8 or wire.checksum(packet.src, packet.dst, packet.proto, packet.body) != 0) return self.drop();
        return switch (packet.proto) {
            icmp => self.control(mac, packet, local, now, out),
            6 => self.tcpPacket(mac, packet, local, now, out),
            17 => self.datagram(mac, packet, ip, local, now, out),
            else => self.drop(),
        };
    }

    noinline fn datagram(self: *Stack, mac: Mac, packet: wire.Packet, ip: []const u8, local: bool, now: u64, out: *Frame) usize {
        const body = packet.body;
        const port = get16(body[2..]);
        if (port == 0 or get16(body[4..]) != body.len or get16(body[6..]) == 0) return self.drop();
        const source = udp.Address{ .ip = packet.src, .port = get16(body), .scope = if (packet.src.scoped()) self.config.index else 0 };
        const metadata = udp.Metadata{
            .destination = packet.dst,
            .ifindex = if (local) lo else @intCast(self.config.index),
            .link = if (packet.dst.isLoopback()) lo else self.config.index,
            .arrival_us = now,
            .hops = packet.hops,
            .traffic = packet.traffic,
        };
        if (packet.dst.isMulticast()) {
            self.ports.fanout(port, source, metadata, body[8..], &self.stats);
            return 0;
        }
        switch (self.ports.deliverResult(&self.config, port, source, metadata, body[8..])) {
            .queued => {
                self.config.info.udp_rx +%= 1;
                return 0;
            },
            .dropped => {
                self.config.info.udp_drops +%= 1;
                return 0;
            },
            .closed => self.config.info.udp_drops +%= 1,
        }
        if (!local and !self.allowError(now)) return 0;
        // Keep the entire ICMPv6 error within the IPv6 minimum link MTU.
        const size = @min(ip.len, 1280 - 48);
        const message = out[start..][0 .. 8 + size];
        message[0..8].* = .{ 1, 4, 0, 0, 0, 0, 0, 0 };
        @memcpy(message[8..], ip[0..size]);
        return finishIcmp(out, self.config.mac, mac, packet.dst, packet.src, self.config.info.hops, message.len);
    }

    noinline fn control(self: *Stack, mac: Mac, packet: wire.Packet, local: bool, now: u64, out: *Frame) usize {
        const body = packet.body;
        const config = &self.config;
        const dst = packet.dst;
        const src = packet.src;
        if (body[0] == 1 and body[1] == 4) {
            // A quote can be shorter than its original datagram. Only the
            // fixed header and the last transmitted UDP header are needed.
            if (body.len < 56 or dst.isMulticast()) return self.drop();
            const ip = body[8..];
            if (ip[0] >> 4 != 6 or ip[6] != 17 or !mem.eql(u8, ip[8..24], &dst.bytes) or
                get16(ip[4..]) < 8 or get16(ip[4..]) != get16(ip[44..])) return self.drop();
            const peer = Address{ .bytes = ip[24..40].* };
            if (peer.isMulticast() or peer.isAny() or (!local and peer.isLoopback())) return self.drop();
            self.ports.refuse(self.config.index, .{ .ip = peer, .port = get16(ip[42..]), .scope = if (peer.scoped()) self.config.index else 0 }, .{ .ip = dst, .port = get16(ip[40..]) }, ip[40..48].*);
            return 0;
        }
        if (body[1] != 0) return self.drop();
        switch (body[0]) {
            128 => {
                const source = if (dst.isMulticast()) config.source(.any, src, self.config.index) catch return self.drop() else dst;
                @memcpy(out[start..][0..body.len], body);
                out[start] = 129;
                return finishIcmp(out, config.mac, mac, source, src, config.info.hops, body.len);
            },
            129 => {
                const pending = if (self.ping) |*value| value else return self.drop();
                if (body.len != 16 or get16(body[4..]) != echo_id or get16(body[6..]) != self.sequence or
                    pending.elapsed != null or !pending.src.eql(dst) or !pending.dst.eql(src) or
                    mem.readInt(u64, body[8..16], .big) != pending.sent) return self.drop();
                pending.elapsed = now -| pending.sent;
                config.info.echo_replies +%= 1;
                self.changed(&self.ping);
                return 0;
            },
            130, 131 => {
                if (local or !self.memberships.receive(packet, now)) return self.drop();
                if (body[0] == 130) config.info.mld_queries +%= 1;
                return 0;
            },
            134, 135, 136 => {
                if (local or packet.hops != 255) return self.drop();
            },
            else => return self.drop(),
        }
        if (body[0] == 134) {
            if (dst.isMulticast() and !dst.eql(.all_nodes)) return self.drop();
            config.advertise(src, body, now) catch return self.drop();
            self.refreshTcp();
            self.resolved();
            self.wakeAll();
            return 0;
        }
        if (body.len < 24) return self.drop();
        const target = Address{ .bytes = body[8..24].* };
        if (!target.wireUnicast()) return self.drop();
        if (body[0] == 136) {
            const solicited = body[4] & 0x40 != 0;
            if (src.isAny() or (dst.isMulticast() and (solicited or !dst.eql(.all_nodes)))) return self.drop();
            const supplied = autoconf.options(body[24..], 2) catch return self.drop();
            if (config.conflict(target)) {
                self.wakeAll();
                return 0;
            }
            if (config.owns(target)) return self.drop();
            config.cache.advertise(target, supplied, solicited, body[4] & 0x20 != 0, now);
            self.resolved();
            return 0;
        }
        const supplied = autoconf.options(body[24..], 1) catch return self.drop();
        const detect = src.isAny();
        if ((dst.isMulticast() and !dst.eql(target.solicitedNode())) or
            (detect and (supplied != null or !dst.isMulticast()))) return self.drop();
        if (detect and config.conflict(target)) {
            self.wakeAll();
            return 0;
        }
        if (!config.owns(target)) return self.drop();
        if (supplied) |learned| {
            config.cache.learn(src, learned, now);
            self.resolved();
        }
        const recipient = if (detect) Address.all_nodes else src;
        const next = if (detect) neighbor.multicastMac(recipient) else mac;
        const reply = out[start..][0..32];
        @memset(reply, 0);
        reply[0] = 136;
        reply[4] = if (detect) 0x20 else 0x60;
        reply[8..24].* = target.bytes;
        option(reply[24..32], 2, config.mac);
        return finishIcmp(out, config.mac, next, target, recipient, 255, 32);
    }
};

const t = std.testing;
const first_mac: Mac = .{ 2, 1, 2, 3, 4, 5 };
const second_mac: Mac = .{ 2, 1, 2, 3, 4, 6 };

fn startTest(stack: *Stack, mac: Mac, frame: *Frame) void {
    stack.config.start(mac, 0);
    while (stack.tick(0, frame) != 0) {}
    while (stack.tick(1_000_000, frame) != 0) {}
}

test "local ICMPv6 and UDP errors work without a NIC and reject spoofed wire sources" {
    var a_tables: TestTables = .{};
    var a = a_tables.stack();
    var tx: Frame = undefined;
    var rx: Frame = undefined;
    const action = try a.beginEcho(.loopback, 0, 1, &tx);
    try t.expect(a.dispatchLocal(&tx, action.packet, &rx, 7));
    try t.expectEqual(6, a.ping.?.elapsed.?);
    try t.expectEqual(2, a.snapshot().local);
    try t.expectEqual(1, a.snapshot().echo_replies);
    const dest = udp.Address{ .ip = .loopback, .port = 2222 };
    const ep = try a.ports.bind(t.allocator, .{ .port = 3000 }, &a.config, 0);
    defer {
        ep.release();
        a.ports.reap(t.allocator);
    }
    try ep.setPeer(dest);
    const packet = try a.beginDatagram(ep, dest, "lost", .{}, 10, &tx);
    var rogue = tx;
    rogue[6..12].* = second_mac;
    try t.expectEqual(0, a.receive(rogue[0..packet.packet], 11, &rx));
    try t.expect(!ep.takeRefusal());
    try t.expect(a.dispatchLocal(&tx, packet.packet, &rx, 12));
    try t.expect(ep.takeRefusal() and !ep.takeRefusal());
    try t.expectEqual(4, a.snapshot().local);
}

test "IPv6 neighbors resolve with NS and NA before echo and full-sized UDP" {
    var a_tables: TestTables = .{};
    var a = a_tables.stack();
    var b_tables: TestTables = .{};
    var b = b_tables.stack();
    var x: Frame = undefined;
    var y: Frame = undefined;
    startTest(&a, first_mac, &x);
    startTest(&b, second_mac, &y);
    const target = b.config.info.link;
    const action = try a.beginEcho(target, 1, 1_100_000, &x);
    try t.expect(action.pending.eql(target));
    const ns = a.tick(1_100_001, &x);
    try t.expectEqual(135, x[start]);
    try t.expectEqual(255, x[21]);
    x[21] = 254;
    try t.expectEqual(0, b.receive(x[0..ns], 1_100_002, &y));
    x[21] = 255;
    const na = b.receive(x[0..ns], 1_100_003, &y);
    try t.expectEqual(136, y[start]);
    try t.expectEqual(0, a.receive(y[0..na], 1_100_004, &x));
    const echo = (try a.beginEcho(target, 1, 1_100_005, &x)).packet;
    const answer = b.receive(x[0..echo], 1_100_006, &y);
    try t.expectEqual(129, y[start]);
    try t.expectEqual(0, a.receive(y[0..answer], 1_100_007, &x));
    try t.expectEqual(2, a.ping.?.elapsed.?);
    const dest = udp.Address{ .ip = target, .port = 1234, .scope = 1 };
    var sender = udp.Endpoint{ .local = .{ .port = 3456 } };
    var receiver = udp.Endpoint{ .local = dest };
    b.ports.slots[0] = &receiver;
    const payload: [native.udp6_max_payload]u8 = @splat(0x36);
    const n = (try a.beginDatagram(&sender, dest, &payload, .{ .traffic = 42, .hops = 10 }, 1_100_008, &x)).packet;
    try t.expectEqual(x.len, n);
    const saved = get16(x[60..]);
    put16(x[60..], 0);
    try t.expectEqual(0, b.receive(&x, 1_100_009, &y));
    try t.expect(receiver.peek() == null);
    put16(x[60..], saved);
    try t.expectEqual(0, b.receive(&x, 1_100_010, &y));
    const received = receiver.peek().?;
    try t.expectEqual(42, received.metadata.traffic);
    try t.expectEqual(10, received.metadata.hops);
    try t.expectEqual(1, received.source.scope);
    try t.expectEqualSlices(u8, &payload, received.data[0..received.len]);
    for (0..5) |i| try t.expectEqual(0, b.receive(&x, 1_100_020 + i, &y));
    try t.expectEqual(4, b.snapshot().udp_rx);
    try t.expectEqual(2, b.snapshot().udp_drops);
    try t.expectEqual(2, receiver.overflows);
}

test "IPv6 duplicate detection ignores malformed probes and rejects real conflicts" {
    var a_tables: TestTables = .{};
    var a = a_tables.stack();
    var b_tables: TestTables = .{};
    var b = b_tables.stack();
    var x: Frame = undefined;
    var y: Frame = undefined;
    a.config.start(first_mac, 0);
    startTest(&b, second_mac, &y);
    a.config.info.link = b.config.info.link;
    _ = a.tick(0, &x);
    const size = a.tick(0, &x);
    try t.expectEqual(135, x[start]);
    const reply = b.receive(x[0..size], 1, &y);
    try t.expectEqual(136, y[start]);
    y[start + 4] ^= 0x40;
    try t.expectEqual(0, a.receive(y[0..reply], 2, &x));
    try t.expectEqual(.tentative, a.config.info.link_state);
    y[start + 4] ^= 0x40;
    try t.expectEqual(0, a.receive(y[0..reply], 3, &x));
    try t.expectEqual(.duplicate, a.config.info.link_state);
}

test "ICMPv6 wire errors are bounded by time and quote no more than the minimum MTU" {
    var a_tables: TestTables = .{};
    var a = a_tables.stack();
    var b_tables: TestTables = .{};
    var b = b_tables.stack();
    var x: Frame = undefined;
    var y: Frame = undefined;
    startTest(&a, first_mac, &x);
    startTest(&b, second_mac, &y);
    const target = b.config.info.link;
    a.config.cache.learn(target, second_mac, 1_000_000);
    var sender = udp.Endpoint{ .local = .{ .port = 8000 } };
    const dest = udp.Address{ .ip = target, .port = 7999, .scope = 1 };
    const payload: [native.udp6_max_payload]u8 = @splat(0x89);
    const n = (try a.beginDatagram(&sender, dest, &payload, .{}, 1_000_001, &x)).packet;
    for (0..8) |_| {
        const size = b.receive(x[0..n], 1_000_010, &y);
        try t.expectEqual(14 + 1280, size);
        const packet = wire.Packet.parse(y[14..size]).?;
        try t.expectEqual(0, wire.checksum(packet.src, packet.dst, 58, packet.body));
        try t.expectEqualSlices(u8, x[14..][0..1232], packet.body[8..]);
    }
    try t.expectEqual(0, b.receive(x[0..n], 1_125_009, &y));
    try t.expectEqual(14 + 1280, b.receive(x[0..n], 1_125_010, &y));
    try t.expectEqual(0, b.receive(x[0..n], 1_125_011, &y));
}

const tcp = @import("tcp.zig");
const TestTables = struct {
    ports: udp.Table = .{},
    connections: streams.Table = .{},

    fn stack(self: *TestTables) Stack {
        return .{ .ports = &self.ports, .connections = &self.connections };
    }
};

const PassivePeer = struct {
    tables: TestTables = .{},
    stack: Stack = undefined,
    child: streams.Flow = undefined,
    buffers: tcp.Buffers = undefined,

    fn allocate(table: *streams.Table, _: u32, target: streams.Ip, request: tcp.Opening) ?*streams.Flow {
        const tables: *TestTables = @fieldParentPtr("connections", table);
        const self: *PassivePeer = @fieldParentPtr("tables", tables);
        self.child = .{ .target = target, .client = .{ .port = request.remote, .local = request.local, .buffers = &self.buffers } };
        return &self.child;
    }
};

test "IPv6 TCP waits for NDP, checks SYN headers and respects both MTUs" {
    var a_tables: TestTables = .{};
    var a = a_tables.stack();
    var b = PassivePeer{};
    b.stack = b.tables.stack();
    var x: Frame = undefined;
    var y: Frame = undefined;
    startTest(&a, first_mac, &x);
    startTest(&b.stack, second_mac, &y);
    a.config.info.mtu = 1280;
    b.stack.config.info.mtu = 1400;
    b.stack.connections.allocate = PassivePeer.allocate;
    const dest = streams.Ip{ .v6 = b.stack.config.info.link };
    var listener: streams.Listener = undefined;
    try b.stack.bindTcp(&listener, .{ .ip = dest, .port = 5050 }, 1_000_000);
    listener.listen(1);
    var buffers: tcp.Buffers = undefined;
    var flow = streams.Flow{ .source = dest.any(), .target = dest, .client = .{ .local = 0, .port = 5050, .buffers = &buffers } };
    const now = 1_100_000;
    try t.expectEqual(0, try a.beginTcp(&flow, now, &x));
    try t.expectEqual(.resolving, flow.state());
    const ns = a.tick(now + 1, &x);
    const na = b.stack.receive(x[0..ns], now + 2, &y);
    _ = a.receive(y[0..na], now + 3, &x);
    const syn = a.tickTcp(&flow, now + 4, &x);
    try t.expectEqual(start + 24, syn);
    try t.expectEqual(1220, get16(x[start + 22 ..]));
    x[start + 5] ^= 1;
    try t.expectEqual(0, b.stack.receive(x[0..syn], now + 5, &y));
    try t.expectEqual(0, listener.pending);
    x[start + 5] ^= 1;
    const reply = b.stack.receive(x[0..syn], now + 6, &y);
    try t.expectEqual(start + 24, reply);
    try t.expectEqual(1340, get16(y[start + 22 ..]));
    const ack = a.receive(y[0..reply], now + 7, &x);
    try t.expectEqual(start + 20, ack);
    _ = b.stack.receive(x[0..ack], now + 8, &y);
    try t.expectEqual(1, listener.count);
    listener.unlink(&b.child);
    try t.expectEqual(1220, b.child.client.peer_mss);
    try t.expectEqual(1220, flow.client.peer_mss);
    const payload: [1220]u8 = @splat(0x6a);
    const n = a.wrapTcp(&flow, flow.client.write(&payload, now + 9, flow.segment(&x)), &x);
    try t.expectEqual(14 + 1280, n);
    const response = b.stack.receive(x[0..n], now + 10, &y);
    try t.expectEqualSlices(u8, &payload, b.child.client.readable());
    _ = a.receive(y[0..response], now + 11, &x);
    var rows: [2]native.Tcp6Info = undefined;
    try t.expectEqual(1, a.tcpInfo(&rows));
    try t.expectEqual(1220, rows[0].acked);
    try t.expectEqual(.established, rows[0].state);
    try t.expectEqual(2, b.stack.tcpInfo(&rows));
    try t.expectEqual(.listen, rows[1].state);
    try t.expectEqual(1220, rows[0].rx_bytes);
    a.config.info.link_state = .duplicate;
    a.refreshTcp();
    try t.expectEqual(error.AddressNotAvailable, flow.client.failed.?);
    try t.expectEqual(1, a.tcpInfo(&rows));
    try t.expectEqual(.failed, rows[0].state);
    flow.dropped.store(true, .release);
    try t.expectEqual(0, a.tcpInfo(&rows));
    try t.expectEqual(1, a.connections.count());
    b.child.dropped.store(true, .release);
    try t.expectEqual(2, b.stack.tcpInfo(&rows));
    b.child.client.sent_fin = true;
    b.child.client.peer_fin = true;
    try t.expectEqual(1, b.stack.tcpInfo(&rows));
    try t.expectEqual(.listen, rows[0].state);
}
