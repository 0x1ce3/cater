//! Layer 3 IPv4 datagram ports and bounded receive queues.
//! The interface mutex serializes lookup, binding and queue mutation.
//! Final file release only publishes a flag, even in non-sleepable contexts.

const std = @import("std");
const native = @import("../../abi/native.zig");
const groups = @import("ip_group.zig");
const ip_address = @import("ip_address.zig");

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
    link: u32 = 0,
    destination: u32,
    local_ip: u32 = 0,
    ifindex: i32 = native.ethernet_index,
    port: u16 = 0,
    overflows: u32 = 0,
    arrival_us: u64,
    ttl: u8,
    tos: u8,
};

const SocketAddress = Address;
const PacketMetadata = Metadata;
const Policy = struct {
    /// Host-order address used for matching.
    pub const Ip = u32;
    /// UDP socket address.
    pub const Address = SocketAddress;
    /// Packet control information.
    pub const Metadata = PacketMetadata;
    /// Primary address of the active lease, zero while unconfigured.
    pub const Interface = u32;
    /// Snapshot required for subnet broadcast binds.
    pub const Bind = struct { interface: u32, mask: u32 = 0 };
    /// Scalar settings that survive pre-bind membership changes.
    pub const Settings = groups.Settings;
    /// Per-file membership list.
    pub const Memberships = groups.Memberships;
    /// Fan-out counters.
    pub const Statistics = native.GroupStats;
    /// Maximum socket count.
    pub const capacity = native.udp_capacity;
    /// Single-frame application data limit.
    pub const max_payload = native.udp_max_payload;
    /// Wildcard IPv4 address.
    pub const any = 0;
    /// Wildcard overlap check for reusable binds.
    pub const overlaps = ip_address.overlaps;
    /// Identify a multicast destination.
    pub const multicast = groups.multicast;

    /// Match an exact IPv4 address.
    pub fn equal(a: u32, b: u32) bool {
        return a == b;
    }

    /// All hosts subscribe on every link.
    pub fn implicit(address: u32) bool {
        return address == groups.all_hosts;
    }

    /// IPv4 bindings have no zone identifier.
    pub fn groupScope(_: SocketAddress, _: i32) bool {
        return true;
    }

    /// DHCP exclusively owns this port.
    pub fn reserved(port: u16) bool {
        return port == 68;
    }

    /// Construct an ordinary unicast bind context.
    pub fn bindContext(interface: u32) Bind {
        return .{ .interface = interface };
    }

    /// Validate all bind forms before the table publishes a port.
    pub fn validate(requested: SocketAddress, context: Bind) !void {
        if (requested.ip != 0 and !ip_address.local(requested.ip, context.interface) and
            !groups.multicast(requested.ip) and !groups.broadcast(requested.ip, context.interface, context.mask))
            return error.AddressNotAvailable;
    }

    /// Resolve a connected wildcard bind using the current route.
    pub fn localAddress(local: SocketAddress, remote: ?SocketAddress, settings: Settings, interface: u32) SocketAddress {
        if (local.ip != 0) return local;
        const peer = remote orelse return local;
        const address = if (groups.multicast(peer.ip))
            (settings.output.select(if (settings.output.index > 0) @intCast(settings.output.index) else native.ethernet_index, interface, 0) catch return local).address
        else
            ip_address.preferred(peer.ip, interface);
        return .{ .ip = address, .port = local.port };
    }
};

const ipv4_ports = @import("udp_table.zig").Ports(Policy);
/// IPv4 datagram including its retained control metadata.
pub const Packet = ipv4_ports.Packet;
/// One reference-pinned UDP receive queue.
pub const Endpoint = ipv4_ports.Endpoint;
/// Per-interface table of IPv4 binds and memberships.
pub const Table = ipv4_ports.Table;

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
    ports.noteSend(1, trace.ep.generation, peer, local, @splat(42));
    ports.refuse(1, local, local, @splat(42));
    ports.refuse(1, peer, local, @splat(0));
    try std.testing.expectEqual(1, trace.wakes);
    ports.refuse(1, peer, local, @splat(42));
    ports.refuse(1, peer, local, @splat(42));
    try std.testing.expectEqual(2, trace.wakes);
}

test "reused connected ports route ICMP quotes to the sender, including after slot reuse" {
    const t = std.testing;
    const peer = Address{ .ip = 0x7f010203, .port = 9000 };
    const local = Address{ .ip = 0x7f000001, .port = 43000 };
    var ports = Table{};
    const a = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, .{ .interface = 0 }, 0);
    defer {
        a.release();
        ports.reap(t.allocator);
    }
    const b = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, .{ .interface = 0 }, 0);
    try a.setPeer(peer);
    try b.setPeer(peer);
    ports.noteSend(1, b.generation, peer, local, @splat(1));
    ports.noteSend(1, a.generation, peer, local, @splat(2));
    ports.refuse(1, peer, local, @splat(2));
    try t.expect(a.takeRefusal() and !b.takeRefusal());
    ports.refuse(1, peer, local, @splat(1));
    try t.expect(!a.takeRefusal() and b.takeRefusal());
    ports.noteSend(1, b.generation, peer, local, @splat(3));
    ports.noteSend(1, a.generation, peer, local, @splat(3));
    ports.refuse(1, peer, local, @splat(3));
    ports.refuse(1, peer, local, @splat(3));
    try t.expect(a.takeRefusal() and !b.takeRefusal());
    const stale = b.generation;
    b.release();
    const c = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, local, .{ .interface = 0 }, 0);
    defer c.release();
    try c.setPeer(peer);
    ports.noteSend(1, stale, peer, local, @splat(4));
    ports.refuse(1, peer, local, @splat(4));
    try t.expect(!c.takeRefusal() and !a.takeRefusal());
}

test "independent interfaces isolate UDP binds, identical quotes and group copies" {
    const t = std.testing;
    const local = Address{ .ip = 0, .port = 41000 };
    const bound = Address{ .ip = 0x0a00020f, .port = local.port };
    const peer = Address{ .ip = 0x0a000202, .port = 53535 };
    var ports: Table = .{};
    const a = try ports.bindSocket(t.allocator, null, .{ .device = 1 }, local, .{ .interface = bound.ip }, 0);
    defer {
        a.release();
        ports.reap(t.allocator);
    }
    const b = try ports.bindSocket(t.allocator, null, .{ .device = 3 }, local, .{ .interface = bound.ip }, 0);
    defer {
        b.release();
        ports.reap(t.allocator);
    }
    try t.expectError(error.AddressInUse, ports.bind(t.allocator, local, bound.ip, 0));
    try t.expectError(error.AddressInUse, ports.bindSocket(t.allocator, null, .{ .device = 3 }, local, .{ .interface = bound.ip }, 0));
    var info = testMetadata(bound.ip);
    info.ifindex = 3;
    try t.expect(ports.deliver(bound.ip, local.port, peer, info, "second"));
    try t.expectEqual(0, a.count);
    try t.expectEqualStrings("second", b.peek().?.data[0..6]);
    b.pop();
    info.destination = groups.all_hosts;
    var stats: native.GroupStats = .{};
    ports.fanout(local.port, peer, info, "group", &stats);
    try t.expectEqual(1, stats.delivered);
    try t.expectEqual(0, a.count);
    try t.expectEqual(1, b.count);
    b.pop();
    try a.connectOn(peer, 1);
    try b.connectOn(peer, 3);
    ports.noteSend(1, a.generation, peer, bound, @splat(9));
    ports.noteSend(3, b.generation, peer, bound, @splat(9));
    ports.refuse(2, peer, bound, @splat(9));
    try t.expect(!a.takeRefusal() and !b.takeRefusal());
    ports.refuse(3, peer, bound, @splat(9));
    try t.expect(!a.takeRefusal() and b.takeRefusal());
    ports.refuse(1, peer, bound, @splat(9));
    try t.expect(a.takeRefusal() and !b.takeRefusal());
}

test "native UDP exchanges reserve ports across interfaces until release" {
    const t = std.testing;
    var ports: Table = .{};
    const a = ports.reserveQuery(1);
    ports.cursor = a;
    const b = ports.reserveQuery(3);
    try t.expect(a != b);
    try t.expectError(error.AddressInUse, ports.bind(t.allocator, .{ .ip = 0, .port = a }, 0, 0));
    ports.releaseQuery(1);
    const socket = try ports.bind(t.allocator, .{ .ip = 0, .port = a }, 0, 0);
    defer {
        socket.release();
        ports.reap(t.allocator);
    }
    try t.expectError(error.AddressInUse, ports.bind(t.allocator, .{ .ip = 0, .port = b }, 0, 0));
    ports.releaseQuery(3);
}
