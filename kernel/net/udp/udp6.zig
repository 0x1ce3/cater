//! Layer 3 IPv6 UDP binding, scope and subscription policy. The shared
//! port table owns the queues. Callers hold the interface mutex, including
//! while resolving a wildcard bind against the current address lifetimes.
const std = @import("std");
const native = @import("cater_abi").native;
const p = @import("cater_abi").posix;
const links = @import("cater_abi").net_link;

/// Network-order IPv6 octets.
pub const Ip = @import("cater_abi").ipv6.Address;
/// The route and bind contexts borrow the same per-interface state.
pub const Interface = @import("../ip_address.zig").Ipv6View;
/// Address ownership and duplicate detection state at bind time.
pub const Bind = Interface;
/// Number of simultaneous IPv6 datagram sockets.
pub const capacity = native.udp6_capacity;
/// Ethernet MTU less the IPv6 and UDP headers.
pub const max_payload = native.udp6_max_payload;
/// Wildcard address.
pub const any = Ip.any;
/// Exact 128-bit equality.
pub const equal = Ip.eql;
/// Test for the multicast prefix.
pub const multicast = Ip.isMulticast;
/// Group fan-out totals used by the interface snapshot.
pub const Statistics = struct { delivered: u64 = 0, dropped: u64 = 0 };

/// Host-order port and interface zone accompanying a wire-order address.
pub const Address = struct {
    ip: Ip = .{},
    port: u16 = 0,
    scope: u32 = 0,

    /// A connected link-local peer must also match the incoming zone.
    pub fn eql(self: Address, other: Address) bool {
        return self.port == other.port and self.ip.eql(other.ip) and self.scope == other.scope;
    }

    /// Reconstruct a Linux sockaddr_in6 including the scope index.
    pub fn name(self: Address) p.SockAddrIn6 {
        return .init(self.ip, self.port, self.scope);
    }

    /// Validate the zone before a bind or foreign address is published.
    pub fn normalize(self: Address, fallback: u32) !Address {
        if (self.ip.mapped() != null) return error.AddressFamilyUnsupported;
        var result = self;
        if (self.ip.scoped()) {
            result.scope = if (self.scope != 0) self.scope else fallback;
            if (result.scope == 0) return error.InvalidArgument;
            if (result.scope > links.capacity + 1) return error.NoDevice;
            if (self.ip.isLinkLocal() and result.scope == native.loopback_index) return error.NoDevice;
            if (self.ip.isMulticast() and self.ip.bytes[1] & 15 == 1 and result.scope != native.loopback_index)
                return error.NoDevice;
        } else result.scope = 0;
        return result;
    }
};

/// Fields retained with a queued packet, including its actual destination.
pub const Metadata = struct {
    destination: Ip,
    ifindex: i32,
    port: u16 = 0,
    overflows: u32 = 0,
    arrival_us: u64,
    hops: u8,
    traffic: u8,
};

/// Socket-wide group selection and outgoing loop policy.
pub const Settings = struct {
    device: u32 = 0,
    reuse: bool = false,
    all: bool = true,
    loop: bool = true,
    index: u32 = 0,
    hops: u8 = 1,
};

const Membership = struct { address: Ip, ifindex: i32 };

/// A subscription follows the open file across fork, dup and fd passing.
pub const Memberships = struct {
    list: [native.membership_capacity]Membership = undefined,
    count: usize = 0,

    /// Enumerate only live group/interface pairs.
    pub fn items(self: *const Memberships) []const Membership {
        return self.list[0..self.count];
    }

    /// Match both group and interface for IP multicast filtering.
    pub fn find(self: *const Memberships, address: Ip, index: i32) ?usize {
        for (self.items(), 0..) |item, i| {
            if (item.address.eql(address) and item.ifindex == index) return i;
        }
        return null;
    }

    /// Reject duplicate or overflowing joins before changing the list.
    pub fn join(self: *Memberships, address: Ip, index: i32) !void {
        if (!address.isMulticast()) return error.InvalidArgument;
        if (self.find(address, index) != null) return error.AddressInUse;
        if (self.count >= self.list.len) return error.NoBufferSpace;
        self.list[self.count] = .{ .address = address, .ifindex = index };
        self.count += 1;
    }

    /// Delete an exact pair without leaving gaps in the active range.
    pub fn leave(self: *Memberships, address: Ip, index: i32) !void {
        const i = self.find(address, index) orelse return error.AddressNotAvailable;
        self.count -= 1;
        self.list[i] = self.list[self.count];
    }
};

/// Wildcard binds overlap any local address of this family.
pub fn overlaps(a: Ip, b: Ip) bool {
    return a.isAny() or b.isAny() or a.eql(b);
}

/// Both link-local and interface-local all-nodes groups are implicit.
pub fn implicit(address: Ip) bool {
    return address.eql(.all_nodes) or address.eql(.fromWords(.{ 0xff01, 0, 0, 0, 0, 0, 0, 1 }));
}

/// A scoped address restricts even a socket listening to all joined groups.
pub fn groupScope(local: Address, index: i32) bool {
    return local.scope == 0 or local.scope == index;
}

/// No in-kernel DHCPv6 client owns a port.
pub fn reserved(_: u16) bool {
    return false;
}

/// Bind validation uses the interface's active address set.
pub fn bindContext(interface: Interface) Bind {
    return interface;
}

/// Reject tentative, expired, mapped and unavailable unicast addresses.
pub fn validate(requested: Address, context: Bind) !void {
    if (requested.ip.isMulticast()) {
        const scope = requested.ip.bytes[1] & 15;
        if (scope == 0 or scope == 15) return error.InvalidArgument;
    } else if (!requested.ip.isAny() and !context.owns(requested.ip)) return error.AddressNotAvailable;
}

/// Return a connected wildcard socket's selected source address.
pub fn localAddress(local: Address, remote: ?Address, settings: Settings, interface: Interface) Address {
    if (!local.ip.isAny()) return local;
    const peer = remote orelse return local;
    const index = if (peer.scope != 0) peer.scope else if (peer.ip.isMulticast()) settings.index else 0;
    const ip = interface.source(.any, peer.ip, index) catch return local;
    return .{ .ip = ip, .port = local.port, .scope = if (ip.scoped()) interface.index else 0 };
}

const ports6 = @import("table.zig").Ports(@This());
/// Retained datagram with address and control records.
pub const Packet = ports6.Packet;
/// A single file's receive and error state.
pub const Endpoint = ports6.Endpoint;
/// Per-interface UDPv6 port and subscription table.
pub const Table = ports6.Table;

test "IPv6 ports reject unassigned binds, share group sockets and isolate scopes" {
    const t = std.testing;
    const info: native.Ipv6Info = .{};
    const config: Interface = .{ .index = native.ethernet_index, .info = &info };
    var ports = Table{};
    var stats = Statistics{};
    const peer = Address{ .ip = .loopback, .port = 7001 };
    const dest = Address{ .ip = .all_nodes, .port = 7002, .scope = 2 };
    try t.expectError(error.AddressNotAvailable, ports.bind(t.allocator, .{ .ip = .fromWords(.{ 0x2001, 0xdb8, 0, 0, 0, 0, 0, 1 }) }, config, 0));
    const a = try ports.bindSocket(t.allocator, null, .{ .reuse = true, .all = false }, .{ .port = dest.port }, config, 0);
    defer {
        a.release();
        ports.reap(t.allocator);
    }
    const b = try ports.bindSocket(t.allocator, null, .{ .reuse = true }, dest, config, 0);
    defer b.release();
    try t.expectEqual(2, b.local.scope);
    const wrong_zone = Metadata{ .destination = dest.ip, .arrival_us = 31, .ifindex = 1, .hops = 1, .traffic = 0 };
    ports.fanout(dest.port, peer, wrong_zone, "other", &stats);
    try t.expectEqual(0, b.count);
    try a.memberships.join(dest.ip, 1);
    const meta = Metadata{ .destination = dest.ip, .arrival_us = 33, .ifindex = 2, .hops = 1, .traffic = 0 };
    ports.fanout(dest.port, peer, meta, "one", &stats);
    try t.expectEqual(0, a.count);
    try t.expectEqual(1, b.count);
    try a.memberships.join(dest.ip, 2);
    ports.fanout(dest.port, peer, meta, "two", &stats);
    try t.expectEqual(1, a.count);
    try t.expectEqual(2, b.count);
    try t.expectEqual(3, stats.delivered);
    try a.setPeer(peer);
    try t.expect(a.localAddress(config).ip.isLoopback());
    try t.expect(ports.deliver(config, dest.port, peer, .{ .destination = .loopback, .arrival_us = 45, .ifindex = 2, .hops = 64, .traffic = 0 }, "ok"));
    try t.expectEqual(1, a.count);
}

/// Per-send control overrides. Zero source and index select the route.
pub const Transmit = struct {
    source: Ip = .{},
    index: u32 = 0,
    hops: ?u8 = null,
    unicast_hops: ?u8 = null,
    traffic: u8 = 0,
};

/// A scope selector must agree with any per-message packet information.
pub fn selectIndex(peer: Address, options: Transmit, settings: Settings, default_link: u32) !u32 {
    if (options.index > links.capacity + 1 or peer.scope > links.capacity + 1) return error.NoDevice;
    if (peer.scope != 0 and options.index != 0 and options.index != peer.scope) return error.InvalidArgument;
    const fixed = if (options.index != 0) options.index else peer.scope;
    if (settings.device != 0) {
        if (fixed != 0 and fixed != settings.device) return error.InvalidArgument;
        if (fixed == 0 and peer.ip.isMulticast() and settings.index != 0 and settings.index != settings.device) return error.InvalidArgument;
        return settings.device;
    }
    if (fixed != 0) return fixed;
    if (peer.ip.isMulticast()) {
        if (settings.index != 0) return settings.index;
        if (peer.ip.bytes[1] & 15 == 1 or default_link == 0) return native.loopback_index;
        return default_link;
    }
    return 0;
}
