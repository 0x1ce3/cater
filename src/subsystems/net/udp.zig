//! Layer 3 IPv4 datagram ports and bounded receive queues.
//! The interface mutex serializes lookup, binding and queue mutation.
//! Final file release only publishes a flag, even in non-sleepable contexts.

const std = @import("std");
const native = @import("../../abi/native.zig");
const groups = @import("ip_group.zig");
const ip_address = @import("ip_address.zig");
const max_payload = native.udp_max_payload;

/// IPv4 socket address in host byte order.
pub const Address = struct {
    ip: u32,
    port: u16,

    /// Both address and port must match a connected peer.
    pub fn eql(self: Address, other: Address) bool {
        return self.ip == other.ip and self.port == other.port;
    }
};

/// Per-transmission snapshot, including any one-shot source selection.
pub const Transmit = struct {
    source: u32 = 0,
    ifindex: i32 = 0,
    ttl: u8 = 64,
    tos: u8 = 0,
};

/// Data captured at ingress, before the reader can block, peek or retry.
pub const Metadata = struct {
    destination: u32,
    local_ip: u32 = 0,
    ifindex: i32 = native.ethernet_index,
    port: u16 = 0,
    overflows: u32 = 0,
    arrival_us: u64,
    ttl: u8,
    tos: u8,
};

/// One complete datagram. A zero length is distinct from an empty queue.
pub const Packet = struct {
    source: Address,
    metadata: Metadata,
    len: usize,
    data: [max_payload]u8,
};

/// A file pins the endpoint, including its reserved head during usercopy.
pub const Endpoint = struct {
    local: Address,
    generation: u64 = 0,
    settings: groups.Settings = .{},
    memberships: groups.Memberships = .{},
    dropped: std.atomic.Value(bool) = .init(false),
    reading: bool = false,
    copying: bool = false,
    peer: ?Address = null,
    read_closed: bool = false,
    write_closed: bool = false,
    drops: u16 = 0,
    overflows: u32 = 0,
    // Match a port-unreachable quote against the last transmitted UDP header.
    last_tx: ?struct { source: u32, header: [8]u8 } = null,
    refused: bool = false,
    reporting: bool = false,
    // A nonblocking send on a cold route retains no caller payload.
    resolving: ?u32 = null,
    retry_us: u64 = 0,

    packets: [4]Packet = undefined,
    first: usize = 0,
    count: usize = 0,

    /// Preserve the explicit binding and discard packets from a previous
    /// association. Never recycle a head pinned by an unlocked user copy.
    pub fn setPeer(self: *Endpoint, peer: ?Address) !void {
        if (self.copying or self.reporting) return error.Busy;
        if (self.peer) |old| {
            if (peer != null and old.eql(peer.?)) return;
        } else if (peer == null) return;
        self.drops +|= @intCast(self.count);
        self.count = 0;
        self.first = 0;
        self.peer = peer;
        self.resolving = null;
        self.last_tx = null;
        self.refused = false;
        self.read_closed = false;
        self.write_closed = false;
    }

    /// Wildcard binds follow the default route to their connected peer.
    pub fn localAddress(self: *const Endpoint, interface: u32) Address {
        if (self.local.ip != 0) return self.local;
        const peer = self.peer orelse return self.local;
        const address = if (groups.multicast(peer.ip))
            (self.settings.output.select(interface, 0) catch return self.local).address
        else
            ip_address.preferred(peer.ip, interface);
        return .{ .ip = address, .port = self.local.port };
    }

    /// A destination override applies to one datagram only.
    pub fn destination(self: *const Endpoint, override: ?Address) !Address {
        if (self.write_closed) return error.PeerClosed;
        return override orelse self.peer orelse error.DestinationRequired;
    }

    /// One queued error is consumed by SO_ERROR or the next transfer.
    pub fn takeRefusal(self: *Endpoint) bool {
        if (!self.refused) return false;
        self.refused = false;
        return true;
    }

    /// A lost reply permits another attempt after the ARP retry interval.
    pub fn writable(self: *const Endpoint, now: u64) bool {
        return !self.write_closed and (self.resolving == null or now >= self.retry_us);
    }

    fn push(self: *Endpoint, source: Address, metadata: Metadata, bytes: []const u8) void {
        // Drop a new arrival on overflow. The oldest packet may be in use
        // by a reader copying to userspace without the interface mutex.
        if (self.read_closed or (self.peer != null and !self.peer.?.eql(source)) or
            bytes.len > max_payload)
        {
            self.drops +|= 1;
            return;
        }
        if (self.count == self.packets.len) {
            self.drops +|= 1;
            self.overflows +%= 1;
            return;
        }
        const packet = &self.packets[(self.first + self.count) % self.packets.len];
        packet.source = source;
        packet.metadata = metadata;
        packet.metadata.port = self.local.port;
        packet.metadata.overflows = self.overflows;
        packet.len = bytes.len;
        @memcpy(packet.data[0..bytes.len], bytes);
        self.count += 1;
    }

    /// Borrows the oldest packet until the single reader calls pop.
    pub fn peek(self: *const Endpoint) ?*const Packet {
        return if (self.count == 0) null else &self.packets[self.first];
    }

    /// Total payload bytes across the occupied ring positions.
    pub fn queuedBytes(self: *const Endpoint) u16 {
        var total: u16 = 0;
        for (0..self.count) |i| total += @intCast(self.packets[(self.first + i) % self.packets.len].len);
        return total;
    }

    /// Consumes one packet including any tail truncated by the caller.
    pub fn pop(self: *Endpoint) void {
        std.debug.assert(self.count != 0);
        self.first = (self.first + 1) % self.packets.len;
        self.count -= 1;
    }

    /// Hands storage back to the table. The caller must not touch it again.
    pub fn release(self: *Endpoint) void {
        self.dropped.store(true, .release);
    }
};

/// UDP binding and subscription table. DHCP owns port 68.
pub const Table = struct {
    slots: [native.udp_capacity]?*Endpoint = @splat(null),
    cursor: u16 = 49152,
    generation: u64 = 0,
    notify: ?*const fn (*const anyopaque) void = null,

    fn find(self: *const Table, address: Address) ?*Endpoint {
        for (self.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.local.port == address.port and ip_address.overlaps(ep.local.ip, address.ip)) return ep;
        }
        return null;
    }

    /// Allocates an ephemeral source port for sockets and native queries.
    pub fn ephemeral(self: *Table, reserved: u16) u16 {
        // At most 16 bound sockets and one pending native UDP request.
        while (true) {
            const port = self.cursor;
            self.cursor = if (port == 65535) 49152 else port + 1;
            if (port != reserved and self.find(.{ .ip = 0, .port = port }) == null) return port;
        }
    }

    /// Allocate storage for membership changes without choosing a source port.
    pub fn reserve(self: *Table, allocator: std.mem.Allocator, settings: groups.Settings) !*Endpoint {
        self.reap(allocator);
        for (&self.slots) |*slot| {
            if (slot.* != null) continue;
            const ep = try allocator.create(Endpoint);
            ep.* = .{ .local = .{ .ip = 0, .port = 0 }, .settings = settings };
            slot.* = ep;
            return ep;
        }
        return error.NoBufferSpace;
    }

    /// Resolve a local address and inspect all overlapping binds before
    /// publishing the port. A failed bind preserves any earlier joins.
    pub fn place(self: *Table, ep: *Endpoint, requested: Address, interface: u32, mask: u32, reserved: u16) !void {
        if (ep.local.port != 0) return error.InvalidArgument;
        if (requested.ip != 0 and !ip_address.local(requested.ip, interface) and
            !groups.multicast(requested.ip) and !groups.broadcast(requested.ip, interface, mask))
            return error.AddressNotAvailable;
        const port = if (requested.port == 0) self.ephemeral(reserved) else requested.port;
        if (port == 68 or port == reserved) return error.AddressInUse;
        for (self.slots) |entry| {
            const other = entry orelse continue;
            if (other.local.port != port or other.dropped.load(.acquire) or !ip_address.overlaps(other.local.ip, requested.ip)) continue;
            if (!ep.settings.reuse or !other.settings.reuse) return error.AddressInUse;
        }
        self.generation +%= 1;
        ep.generation = self.generation;
        ep.local = .{ .ip = requested.ip, .port = port };
    }

    /// Bind a fresh socket or rebind an unnumbered membership holder.
    pub fn bindSocket(self: *Table, allocator: std.mem.Allocator, previous: ?*Endpoint, settings: groups.Settings, requested: Address, interface: u32, mask: u32, reserved: u16) !*Endpoint {
        const ep = previous orelse try self.reserve(allocator, settings);
        errdefer if (previous == null) {
            ep.release();
            self.reap(allocator);
        };
        try self.place(ep, requested, interface, mask, reserved);
        return ep;
    }

    /// Bind a new ordinary endpoint without any preconfigured options.
    pub fn bind(self: *Table, allocator: std.mem.Allocator, requested: Address, interface: u32, reserved: u16) !*Endpoint {
        return self.bindSocket(allocator, null, .{}, requested, interface, 0, reserved);
    }

    /// Reports whether the timer can stop reaping after a device failure.
    pub fn empty(self: *const Table) bool {
        for (self.slots) |slot| if (slot != null) return false;
        return true;
    }

    /// Releases dropped endpoints under the interface mutex.
    pub fn reap(self: *Table, allocator: std.mem.Allocator) void {
        for (&self.slots) |*slot| {
            const ep = slot.* orelse continue;
            if (ep.dropped.load(.acquire)) {
                slot.* = null;
                allocator.destroy(ep);
            }
        }
    }

    /// Record the actual sender even when several reusable binds share
    /// a tuple. An identical ICMP quote can describe only the latest send.
    pub fn noteSend(self: *const Table, generation: u64, dest: Address, local: Address, header: [8]u8) void {
        for (self.slots) |entry| {
            const ep = entry orelse continue;
            if (ep.local.port != local.port or ep.dropped.load(.acquire)) continue;
            const peer = ep.peer orelse continue;
            if (!peer.eql(dest)) continue;
            if (ep.generation == generation) {
                ep.last_tx = .{ .source = local.ip, .header = header };
            } else if (ep.last_tx) |other| {
                if (other.source == local.ip and std.mem.eql(u8, &other.header, &header)) ep.last_tx = null;
            }
        }
    }

    /// A stale quote after a peer change or a duplicate ICMP error is ignored.
    pub fn refuse(self: *const Table, dest: Address, local: Address, header: [8]u8) void {
        for (self.slots) |entry| {
            const ep = entry orelse continue;
            if (ep.local.port != local.port or ep.dropped.load(.acquire)) continue;
            const peer = ep.peer orelse continue;
            const sent = ep.last_tx orelse continue;
            if (!peer.eql(dest) or sent.source != local.ip or !std.mem.eql(u8, &sent.header, &header)) continue;
            ep.last_tx = null;
            ep.refused = true;
            if (self.notify) |wake| wake(ep);
            return;
        }
    }

    // Unicast goes to one socket. Prefer the connected peer and the exact
    // local address, breaking ties by bind order rather than by slot reuse.
    fn select(self: *const Table, interface: u32, dest: Address, source: Address) ?*Endpoint {
        var chosen: ?*Endpoint = null;
        var best: u8 = 0;
        for (self.slots) |entry| {
            const ep = entry orelse continue;
            if (ep.local.port != dest.port or !ip_address.overlaps(ep.local.ip, dest.ip) or ep.dropped.load(.acquire)) continue;
            if (ep.peer) |peer| {
                if (!peer.eql(source) or ep.localAddress(interface).ip != dest.ip) continue;
            }
            const score: u8 = @as(u8, @intFromBool(ep.peer != null)) * 2 + @as(u8, @intFromBool(ep.local.ip != 0));
            if (chosen == null or score > best or (score == best and ep.generation > chosen.?.generation)) {
                chosen = ep;
                best = score;
            }
        }
        return chosen;
    }

    fn enqueue(self: *const Table, ep: *Endpoint, source: Address, metadata: Metadata, bytes: []const u8) bool {
        const count = ep.count;
        ep.push(source, metadata, bytes);
        if (ep.count == count) return false;
        if (self.notify) |wake| wake(ep);
        return true;
    }

    /// Return false for a closed port or unmatched peer. A queue at capacity
    /// still belongs to a live socket and must not generate a refusal.
    pub fn deliver(self: *const Table, interface: u32, port: u16, source: Address, metadata: Metadata, bytes: []const u8) bool {
        const ep = self.select(interface, .{ .ip = metadata.destination, .port = port }, source) orelse {
            for (self.slots) |entry| {
                const rejected = entry orelse continue;
                if (rejected.local.port == port and rejected.peer != null and !rejected.dropped.load(.acquire) and
                    rejected.localAddress(interface).ip == metadata.destination) rejected.drops +|= 1;
            }
            return false;
        };
        _ = self.enqueue(ep, source, metadata, bytes);
        return true;
    }

    fn joined(self: *const Table, address: u32, index: i32) bool {
        if (address == groups.all_hosts) return true;
        for (self.slots) |entry| {
            const ep = entry orelse continue;
            if (!ep.dropped.load(.acquire) and ep.memberships.find(address, index) != null) return true;
        }
        return false;
    }

    /// Each subscriber owns an independent ring and overflow counter.
    /// A full queue cannot prevent delivery to any other matching port.
    pub fn fanout(self: *const Table, port: u16, source: Address, metadata: Metadata, bytes: []const u8, stats: *native.GroupStats) void {
        const group = groups.multicast(metadata.destination);
        if (group and !self.joined(metadata.destination, metadata.ifindex)) return;
        for (self.slots) |entry| {
            const ep = entry orelse continue;
            if (ep.local.port != port or ep.dropped.load(.acquire) or !ip_address.overlaps(ep.local.ip, metadata.destination)) continue;
            if (group and !ep.settings.all and ep.memberships.find(metadata.destination, metadata.ifindex) == null) continue;
            if (ep.peer) |peer| {
                if (!peer.eql(source)) continue;
            }
            if (self.enqueue(ep, source, metadata, bytes)) {
                stats.delivered +%= 1;
            } else stats.dropped +%= 1;
        }
    }
};

fn testMetadata(destination: u32) Metadata {
    return .{ .destination = destination, .arrival_us = 10, .ttl = 64, .tos = 0 };
}

test "overflow metadata counts only queue pressure before a packet arrived" {
    const t = std.testing;
    const peer = Address{ .ip = 2, .port = 91 };
    var ep = Endpoint{ .local = .{ .ip = 1, .port = 77 }, .peer = peer };
    for (0..4) |_| ep.push(peer, testMetadata(1), "");
    ep.push(.{ .ip = 2, .port = 90 }, testMetadata(1), "filtered");
    ep.push(peer, testMetadata(1), "full");
    try t.expectEqual(2, ep.drops);
    try t.expectEqual(1, ep.overflows);
    for (0..4) |_| {
        try t.expectEqual(0, ep.peek().?.metadata.overflows);
        ep.pop();
    }
    ep.push(peer, testMetadata(1), "next");
    try t.expectEqual(1, ep.peek().?.metadata.overflows);
    try t.expectEqual(77, ep.peek().?.metadata.port);
}

test "UDP ports exclude DHCP, pending queries and other binds until final release" {
    const t = std.testing;
    var table: Table = .{};
    const local: Address = .{ .ip = 0, .port = 49152 };
    const ep = try table.bind(t.allocator, local, 1, 0);
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 1, .port = local.port }, 1, 0));
    try t.expectError(error.AddressNotAvailable, table.bind(t.allocator, .{ .ip = 2, .port = 9000 }, 1, 0));
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 0, .port = 68 }, 1, 0));
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 0, .port = 8000 }, 1, 8000));
    table.cursor = 65535;
    try t.expectEqual(65535, table.ephemeral(0));
    try t.expectEqual(49154, table.ephemeral(49153));
    ep.release();
    const next = try table.bind(t.allocator, local, 1, 0);
    try t.expect(next.peek() == null);
    next.release();
    table.reap(t.allocator);
}

test "UDP queue preserves packet boundaries, empty packets and the head on overflow" {
    const t = std.testing;
    var table: Table = .{};
    const dest: Address = .{ .ip = 1, .port = 7000 };
    const src: Address = .{ .ip = 2, .port = 8000 };
    const ep = try table.bind(t.allocator, dest, 1, 0);
    defer {
        ep.release();
        table.reap(t.allocator);
    }
    _ = table.deliver(dest.ip, dest.port, src, testMetadata(3), "wrong address");
    _ = table.deliver(dest.ip, src.port, dest, testMetadata(src.ip), "wrong port");
    try t.expect(ep.peek() == null);
    for ([_][]const u8{ "first", "", "third", "fourth", "overflow" }) |msg| {
        try t.expect(table.deliver(dest.ip, dest.port, src, testMetadata(dest.ip), msg));
    }
    try t.expectEqual(16, ep.queuedBytes());
    try t.expectEqual(src, ep.peek().?.source);
    try t.expectEqualStrings("first", ep.peek().?.data[0..ep.peek().?.len]);
    ep.pop();
    _ = table.deliver(dest.ip, dest.port, src, testMetadata(dest.ip), "wrap");
    try t.expectEqual(15, ep.queuedBytes());
    for ([_][]const u8{ "", "third", "fourth", "wrap" }) |msg| {
        const pkt = ep.peek().?;
        try t.expectEqualStrings(msg, pkt.data[0..pkt.len]);
        ep.pop();
    }
    try t.expect(ep.peek() == null);
}

test "UDP endpoint count is bounded and reusable" {
    const t = std.testing;
    var table: Table = .{};
    const any: Address = .{ .ip = 0, .port = 0 };
    for (0..table.slots.len) |_| _ = try table.bind(t.allocator, any, 0, 0);
    try t.expectError(error.NoBufferSpace, table.bind(t.allocator, any, 0, 0));
    for (table.slots) |slot| slot.?.release();
    table.reap(t.allocator);
    for (table.slots) |slot| try t.expect(slot == null);
}

test "connected UDP filters both peer fields and protects the borrowed head" {
    const t = std.testing;
    const local = Address{ .ip = 0, .port = 3210 };
    const first = Address{ .ip = 2, .port = 9 };
    const other = Address{ .ip = 2, .port = 10 };
    var ep: Endpoint = .{ .local = local };
    try ep.setPeer(first);
    try t.expectEqual(@as(u32, 1), ep.localAddress(1).ip);
    try t.expectEqual(other, try ep.destination(other));
    try t.expectEqual(first, try ep.destination(null));
    ep.push(other, testMetadata(1), "wrong port");
    ep.push(.{ .ip = 3, .port = 9 }, testMetadata(1), "wrong address");
    ep.push(first, testMetadata(1), "good");
    try t.expectEqual(2, ep.drops);
    try t.expectEqual(4, ep.queuedBytes());
    ep.copying = true;
    try t.expectError(error.Busy, ep.setPeer(other));
    ep.copying = false;
    try ep.setPeer(first);
    try t.expectEqual(1, ep.count);
    try ep.setPeer(other);
    try t.expect(ep.peek() == null);
    try t.expectEqual(3, ep.drops);
    ep.write_closed = true;
    try t.expectError(error.PeerClosed, ep.destination(first));
    try ep.setPeer(null);
    try t.expectError(error.DestinationRequired, ep.destination(null));
    try t.expectEqual(local, ep.localAddress(1));
    ep.push(first, testMetadata(1), "");
    try t.expect(ep.peek() != null);
}

test "UDP drop counter saturates and shutdown stops queue growth" {
    const t = std.testing;
    const addr = Address{ .ip = 1, .port = 8080 };
    var ep: Endpoint = .{ .local = addr, .drops = 65534 };
    ep.push(addr, testMetadata(1), "queued");
    ep.read_closed = true;
    ep.push(addr, testMetadata(1), "discard");
    ep.push(addr, testMetadata(1), "discard");
    try t.expectEqual(65535, ep.drops);
    try t.expectEqual(1, ep.count);
}

test "only accepted UDP packets and matching errors signal the bound endpoint" {
    const Trace = struct {
        ep: Endpoint,
        wakes: usize = 0,
        fn notify(key: *const anyopaque) void {
            const ep: *Endpoint = @ptrCast(@alignCast(@constCast(key)));
            const trace: *@This() = @fieldParentPtr("ep", ep);
            trace.wakes += 1;
        }
    };
    const local = Address{ .ip = 1, .port = 3221 };
    const peer = Address{ .ip = 2, .port = 9 };
    var trace = Trace{ .ep = .{ .local = local } };
    try trace.ep.setPeer(peer);
    var ports = Table{ .notify = Trace.notify };
    ports.slots[0] = &trace.ep;
    _ = ports.deliver(local.ip, local.port, local, testMetadata(local.ip), "filtered");
    try std.testing.expectEqual(0, trace.wakes);
    _ = ports.deliver(local.ip, local.port, peer, testMetadata(local.ip), "");
    try std.testing.expectEqual(1, trace.wakes);
    ports.noteSend(trace.ep.generation, peer, local, @splat(42));
    ports.refuse(local, local, @splat(42));
    ports.refuse(peer, local, @splat(0));
    try std.testing.expectEqual(1, trace.wakes);
    ports.refuse(peer, local, @splat(42));
    ports.refuse(peer, local, @splat(42));
    try std.testing.expectEqual(2, trace.wakes);
}

test "reused connected ports route ICMP quotes to the sender, including after slot reuse" {
    const t = std.testing;
    const peer = Address{ .ip = 0x7f010203, .port = 9000 };
    const local = Address{ .ip = 0x7f000001, .port = 43000 };
    var ports = Table{};
    const a = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, 0, 0, 0);
    defer {
        a.release();
        ports.reap(t.allocator);
    }
    const b = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, 0, 0, 0);
    try a.setPeer(peer);
    try b.setPeer(peer);
    ports.noteSend(b.generation, peer, local, @splat(1));
    ports.noteSend(a.generation, peer, local, @splat(2));
    ports.refuse(peer, local, @splat(2));
    try t.expect(a.takeRefusal() and !b.takeRefusal());
    ports.refuse(peer, local, @splat(1));
    try t.expect(!a.takeRefusal() and b.takeRefusal());
    ports.noteSend(b.generation, peer, local, @splat(3));
    ports.noteSend(a.generation, peer, local, @splat(3));
    ports.refuse(peer, local, @splat(3));
    ports.refuse(peer, local, @splat(3));
    try t.expect(a.takeRefusal() and !b.takeRefusal());
    const stale = b.generation;
    b.release();
    const c = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, 0, 0, 0);
    defer c.release();
    try c.setPeer(peer);
    ports.noteSend(stale, peer, local, @splat(4));
    ports.refuse(peer, local, @splat(4));
    try t.expect(!c.takeRefusal() and !a.takeRefusal());
}
