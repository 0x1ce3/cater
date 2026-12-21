//! Layer 3 IPv4 local-address policy. The network owner supplies a consistent
//! lease snapshot. These helpers hold no mutable state and use host byte order.

const native = @import("../../abi/native.zig");

/// Unicast loopback aliases exclude the network and broadcast endpoints.
pub fn loopback(ip: u32) bool {
    return ip >= native.loopback_address and ip < 0x7fffffff;
}

/// The assigned Ethernet address also has a host-local route.
pub fn local(ip: u32, address: u32) bool {
    return loopback(ip) or (ip != 0 and ip == address);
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
