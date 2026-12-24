//! Layer 3 address selection for both IP families. The network owner
//! supplies a stable lease or advertisement. IPv4 uses host byte order
//! and IPv6 uses network-order octets.

const native = @import("cater_abi").native;

const Address6 = @import("cater_abi").ipv6.Address;

/// Offset after the Ethernet and fixed IPv4 headers.
pub const ipv4_payload_start = 14 + 20;
/// Offset after the Ethernet and fixed IPv6 headers.
pub const ipv6_payload_start = 14 + 40;

/// A transport-independent address. The tag keeps unrelated port spaces apart.
pub const Ip = union(enum) {
    v4: u32,
    v6: Address6,

    /// An exact match includes the address family.
    pub fn eql(self: Ip, other: Ip) bool {
        return switch (self) {
            .v4 => |a| other == .v4 and a == other.v4,
            .v6 => |a| other == .v6 and a.eql(other.v6),
        };
    }

    /// Wildcard for a new unbound socket in the same family.
    pub fn any(self: Ip) Ip {
        return if (self == .v4) .{ .v4 = 0 } else .{ .v6 = .any };
    }

    /// A wildcard overlaps every binding in the same address family.
    pub fn overlaps(self: Ip, other: Ip) bool {
        return switch (self) {
            .v4 => |a| other == .v4 and (a == 0 or other.v4 == 0 or a == other.v4),
            .v6 => |a| other == .v6 and (a.isAny() or other.v6.isAny() or a.eql(other.v6)),
        };
    }
};

/// Unicast loopback aliases exclude the network and broadcast endpoints.
pub fn loopback(ip: u32) bool {
    return ip >= native.loopback_address and ip < 0x7fffffff;
}

/// The assigned Ethernet address also has a host-local route.
pub fn local(ip: u32, address: u32) bool {
    return loopback(ip) or (ip != 0 and ip == address);
}

/// Recognize a usable external peer, excluding the subnet endpoints and
/// special ranges handled by the local, multicast and broadcast paths.
pub fn unicast(ip: u32, address: u32, mask: u32) bool {
    const first = ip >> 24;
    if (first == 0 or first == 127 or first >= 224 or ip == address) return false;
    return (ip ^ address) & mask != 0 or (ip & ~mask != 0 and ip & ~mask != ~mask);
}

/// Resolve unicast packets and route queries with identical peer validation.
pub fn nextHop(target: u32, address: u32, mask: u32, gateway: u32) error{InvalidAddress}!u32 {
    if (local(target, address)) return target;
    if (address == 0 or !unicast(target, address, mask)) return error.InvalidAddress;
    const hop = if ((target ^ address) & mask == 0) target else gateway;
    if (!unicast(hop, address, mask)) return error.InvalidAddress;
    return hop;
}

/// Wildcard binds overlap all addresses of the same protocol and port.
pub fn overlaps(a: u32, b: u32) bool {
    return a == 0 or b == 0 or a == b;
}

/// Pick the source used for a wildcard active open.
pub fn preferred(target: u32, address: u32) u32 {
    return if (loopback(target)) native.loopback_address else address;
}

/// Explicit sources must still be assigned. Never route a loopback source
/// through an external link, including on an otherwise valid gateway route.
pub fn source(bound: u32, target: u32, address: u32) error{AddressNotAvailable}!u32 {
    if (bound == 0) return preferred(target, address);
    if (!local(bound, address) or (loopback(bound) and !local(target, address))) return error.AddressNotAvailable;
    return bound;
}

/// A borrowed view of address lifetimes and routing information. The
/// caller holds the network mutex or supplies a stable netlink snapshot.
pub const Ipv6View = struct {
    index: u32,
    info: *const native.Ipv6Info,

    /// Check live or copied IPv6 ownership using identical address-state rules.
    pub fn owns(self: Ipv6View, address: Address6) bool {
        const info = self.info;
        if (address.isLoopback()) return true;
        if (info.link_state != .preferred) return false;
        if (info.link.eql(address)) return true;
        return (info.global_state == .preferred or info.global_state == .deprecated) and info.global.eql(address);
    }

    /// Prefer the destination itself for local delivery, then a source
    /// matching the scope of the route. Never leak ::1 onto the link.
    pub fn source(self: Ipv6View, bound: Address6, dest: Address6, index: u32) !Address6 {
        if (dest.isAny() or dest.mapped() != null) return error.InvalidAddress;
        if (index != 0 and index != self.index and index != native.loopback_index) return error.NoDevice;
        if (dest.isMulticast() and (dest.bytes[1] & 15 == 0 or dest.bytes[1] & 15 == 15)) return error.InvalidAddress;
        if (!bound.isAny() and !self.owns(bound)) return error.AddressNotAvailable;
        if (self.owns(dest)) {
            if (dest.isLoopback() and index == self.index) return error.NoDevice;
            if (dest.isLinkLocal() and index == native.loopback_index) return error.NoDevice;
            return if (bound.isAny()) dest else bound;
        }
        if (index == native.loopback_index) {
            if (!dest.isMulticast()) return error.NetworkUnreachable;
            if (!bound.isAny() and !bound.isLoopback()) return error.AddressNotAvailable;
            return .loopback;
        }
        if (self.info.link_state != .preferred or (dest.isMulticast() and dest.bytes[1] & 15 == 1))
            return error.NetworkUnreachable;
        if (bound.isLoopback()) return error.AddressNotAvailable;
        if (!bound.isAny()) return bound;
        if (dest.scoped()) return self.info.link;
        if (self.info.global_state == .preferred or self.info.global_state == .deprecated) return self.info.global;
        return error.NetworkUnreachable;
    }

    /// Map an external unicast destination to its on-link next hop.
    pub fn nextHop(self: Ipv6View, dest: Address6) !Address6 {
        if (dest.isLinkLocal() or dest.isMulticast() or
            (self.info.prefix_len != 0 and dest.matches(self.info.prefix, self.info.prefix_len))) return dest;
        if (self.info.router.isAny()) return error.NetworkUnreachable;
        return self.info.router;
    }
};

test "IPv6 transport views follow interface lifetime and zone changes" {
    const t = @import("std").testing;
    const address: Address6 = .fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 1 });
    var info: native.Ipv6Info = .{ .link = address, .link_state = .tentative };
    const view: Ipv6View = .{ .index = native.ethernet_index, .info = &info };
    try t.expect(!view.owns(address));
    try t.expectError(error.AddressNotAvailable, view.source(address, .loopback, 0));
    info.link_state = .preferred;
    try t.expect(view.owns(address));
    try t.expectEqual(address, try view.source(.any, address, view.index));
    try t.expectError(error.NoDevice, view.source(.any, address, native.loopback_index));
    info.link_state = .duplicate;
    try t.expect(!view.owns(address));
}
