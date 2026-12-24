//! Linux ABI addresses and message records. Address conversion preserves
//! wire byte order. Vector descriptors borrow their buffers for one call.

const std = @import("std");

/// Local interprocess socket address family.
pub const AF_UNIX: u16 = 1;
/// IPv4 socket address family.
pub const AF_INET: u16 = 2;
/// Linux kernel messaging socket family.
pub const AF_NETLINK: u16 = 16;

/// Remove a UDP default peer without binding a new port.
pub const AF_UNSPEC: u16 = 0;

/// Linux IPv6 socket API (RFC 3493 and RFC 3542).
pub const AF_INET6: u16 = 10;

/// Linux ip_mreq. Both IPv4 addresses are in network order.
pub const IpMreq = extern struct {
    imr_multiaddr: u32,
    imr_interface: u32 = 0,
};

/// Linux ip_mreqn. The interface index is in host order.
pub const IpMreqn = extern struct {
    imr_multiaddr: u32 = 0,
    imr_address: u32 = 0,
    imr_ifindex: i32 = 0,
};

/// Linux in_pktinfo. Both IPv4 fields are in network byte order.
pub const InPktInfo = extern struct {
    ipi_ifindex: i32 = 0,
    ipi_spec_dst: u32 = 0,
    ipi_addr: u32 = 0,
};

/// Linux sockaddr_un. Abstract names may contain any byte.
pub const SockAddrUn = extern struct {
    sun_family: u16 = AF_UNIX,
    sun_path: [108]u8 = @splat(0),
};

/// A counted local address. The extra return byte permits the Linux
/// terminator for a pathname occupying the entire sun_path on input.
pub const LocalAddress = struct {
    storage: [@sizeOf(SockAddrUn) + 1]u8 = std.mem.toBytes(AF_UNIX) ++ @as([109]u8, @splat(0)),
    len: u32 = 2,

    /// Preserve all bytes of an abstract name, including trailing zeroes.
    pub fn abstract(name: []const u8) !LocalAddress {
        if (name.len > 107) return error.NameTooLong;
        var result = LocalAddress{ .len = @intCast(name.len + 3) };
        @memcpy(result.storage[3..result.len], name);
        return result;
    }

    /// Build a pathname address. Only the optional final NUL may be omitted.
    pub fn pathname(path: []const u8) !LocalAddress {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
        if (path.len > 108) return error.NameTooLong;
        var result = LocalAddress{ .len = @intCast(path.len + 3) };
        @memcpy(result.storage[2..][0..path.len], path);
        return result;
    }

    /// Decode a family-only, abstract or filesystem name without reading padding.
    pub fn decode(wire: []const u8) !LocalAddress {
        if (wire.len < 2 or wire.len > @sizeOf(SockAddrUn)) return error.InvalidArgument;
        if (std.mem.bytesToValue(u16, wire[0..2]) != AF_UNIX) return error.AddressFamilyUnsupported;
        if (wire.len == 2) return .{};
        if (wire[2] == 0) return abstract(wire[3..]);
        return pathname(std.mem.sliceTo(wire[2..], 0));
    }

    /// Slice for bind, connect and addressed datagram sends.
    pub fn input(self: *const LocalAddress) []const u8 {
        return self.storage[0..@min(self.len, @sizeOf(SockAddrUn))];
    }

    /// Return the exact address, including any appended pathname terminator.
    pub fn bytes(self: *const LocalAddress) []const u8 {
        return self.storage[0..self.len];
    }

    /// Return a filesystem path excluding NUL, or null for any other address.
    pub fn pathName(self: *const LocalAddress) ?[]const u8 {
        if (self.len <= 2 or self.storage[2] == 0) return null;
        return self.storage[2 .. self.len - 1];
    }
};

test "local addresses preserve embedded zeroes and distinguish unnamed sockets" {
    const t = std.testing;
    const unnamed = try LocalAddress.decode(std.mem.asBytes(&AF_UNIX));
    const empty = try LocalAddress.abstract("");
    try t.expectEqual(2, unnamed.len);
    try t.expectEqual(3, empty.len);
    const name = try LocalAddress.abstract("a\x00b\x00");
    const copy = try LocalAddress.decode(name.input());
    try t.expectEqualSlices(u8, "a\x00b\x00", copy.bytes()[3..]);
    try t.expect(copy.pathName() == null);
    try t.expectError(error.NameTooLong, LocalAddress.abstract(&@as([108]u8, @splat('x'))));
    try t.expectError(error.AddressFamilyUnsupported, LocalAddress.decode(std.mem.asBytes(&AF_INET)));
    try t.expectError(error.InvalidArgument, LocalAddress.decode(&.{0}));
}

test "local pathname lengths include one terminator even at the 108-byte boundary" {
    const t = std.testing;
    var padded = SockAddrUn{};
    @memcpy(padded.sun_path[0..5], "abc\x00d");
    const name = try LocalAddress.decode(std.mem.asBytes(&padded));
    try t.expectEqual(6, name.len);
    try t.expectEqualSlices(u8, "abc", name.pathName().?);
    const full = try LocalAddress.pathname(&@as([108]u8, @splat('z')));
    try t.expectEqual(110, full.input().len);
    const returned = try LocalAddress.decode(full.input());
    try t.expectEqual(111, returned.len);
    try t.expectEqual(0, returned.bytes()[110]);
    try t.expectEqualSlices(u8, &@as([108]u8, @splat('z')), returned.pathName().?);
    try t.expectError(error.NameTooLong, LocalAddress.pathname(&@as([109]u8, @splat('z'))));
    try t.expectError(error.InvalidArgument, LocalAddress.pathname("a\x00b"));
}

/// Linux sockaddr_in. The family is native endian, the port and address
/// are stored in wire order independently of host endianness.
pub const SockAddrIn = extern struct {
    sin_family: u16 = AF_INET,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [8]u8 = @splat(0),

    /// Encodes a numeric IPv4 address and port, both in host byte order.
    pub fn init(address: u32, port: u16) SockAddrIn {
        return .{
            .sin_port = std.mem.nativeToBig(u16, port),
            .sin_addr = std.mem.nativeToBig(u32, address),
        };
    }

    /// Returns the IPv4 address with its first octet in bits 31 through 24.
    pub fn addressValue(self: SockAddrIn) u32 {
        return std.mem.bigToNative(u32, self.sin_addr);
    }

    /// Returns the destination port in host byte order.
    pub fn portValue(self: SockAddrIn) u16 {
        return std.mem.bigToNative(u16, self.sin_port);
    }
};

/// Linux 64-bit msghdr. Addresses are user virtual addresses. Explicit
/// padding keeps the layout independent of the host compiler's ABI.
pub const MsgHdr = extern struct {
    msg_name: u64 = 0,
    msg_namelen: u32 = 0,
    _pad0: u32 = 0,
    msg_iov: u64 = 0,
    msg_iovlen: u64 = 0,
    msg_control: u64 = 0,
    msg_controllen: u64 = 0,
    msg_flags: u32 = 0,
    _pad1: u32 = 0,

    /// Borrow a vector table for a synchronous message operation.
    pub fn init(iov: []const IoVec) MsgHdr {
        return .{ .msg_iov = @intFromPtr(iov.ptr), .msg_iovlen = iov.len };
    }
};

/// Linux mmsghdr. Each completed message gets its own byte count.
pub const MMsgHdr = extern struct {
    msg_hdr: MsgHdr = .{},
    msg_len: u32 = 0,
    _pad: u32 = 0,
};

/// POSIX scatter/gather I/O vector.
pub const IoVec = extern struct {
    iov_base: u64 = 0,
    iov_len: u64 = 0,

    /// Borrow a read-only range for writev or sendmsg.
    pub fn input(bytes: []const u8) IoVec {
        return .{ .iov_base = @intFromPtr(bytes.ptr), .iov_len = bytes.len };
    }

    /// Borrow a writable range for readv or recvmsg.
    pub fn output(bytes: []u8) IoVec {
        return input(bytes);
    }
};

/// Linux sockaddr_in6. The address, port and flow field are in wire order.
pub const SockAddrIn6 = extern struct {
    sin6_family: u16 = AF_INET6,
    sin6_port: u16 = 0,
    sin6_flowinfo: u32 = 0,
    sin6_addr: @import("../ipv6.zig").Address = .{},
    sin6_scope_id: u32 = 0,

    /// Encode a host-order port and numeric scope.
    pub fn init(address: @import("../ipv6.zig").Address, port: u16, scope: u32) SockAddrIn6 {
        return .{ .sin6_addr = address, .sin6_port = std.mem.nativeToBig(u16, port), .sin6_scope_id = scope };
    }

    /// Read the port in host order.
    pub fn portValue(self: SockAddrIn6) u16 {
        return std.mem.bigToNative(u16, self.sin6_port);
    }
};

/// Linux in6_pktinfo, used for both send and receive.
pub const In6PktInfo = extern struct {
    ipi6_addr: @import("../ipv6.zig").Address = .{},
    ipi6_ifindex: u32 = 0,
};

/// Linux ipv6_mreq. Zero selects the default interface.
pub const Ipv6Mreq = extern struct {
    ipv6mr_multiaddr: @import("../ipv6.zig").Address,
    ipv6mr_interface: u32 = 0,
};

test "Linux IPv6 names and per-message packet information" {
    const t = std.testing;
    const address = SockAddrIn6.init(.loopback, 0xabcd, 2);
    try t.expectEqual(28, @sizeOf(SockAddrIn6));
    try t.expectEqual(8, @offsetOf(SockAddrIn6, "sin6_addr"));
    try t.expectEqual(24, @offsetOf(SockAddrIn6, "sin6_scope_id"));
    try t.expectEqualStrings("\xab\xcd", std.mem.asBytes(&address)[2..4]);
    try t.expectEqual(0xabcd, address.portValue());
    try t.expectEqual(20, @sizeOf(In6PktInfo));
    try t.expectEqual(20, @sizeOf(Ipv6Mreq));
}
