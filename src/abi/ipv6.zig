//! Layer 0 IPv6 wire address shared by the kernel and userspace. All
//! addresses stay in network byte order. Operations are pure and bounded.
const std = @import("std");
const mem = std.mem;

/// Sixteen consecutive octets, suitable for Linux in6_addr and wire headers.
pub const Address = extern struct {
    bytes: [16]u8 = @splat(0),

    /// Wildcard bind and unspecified discovery source.
    pub const any = Address{};
    /// Host-local loopback address.
    pub const loopback = fromWords(.{ 0, 0, 0, 0, 0, 0, 0, 1 });
    /// All IPv6 nodes on the link.
    pub const all_nodes = fromWords(.{ 0xff02, 0, 0, 0, 0, 0, 0, 1 });
    /// Routers accepting solicitations on the link.
    pub const all_routers = fromWords(.{ 0xff02, 0, 0, 0, 0, 0, 0, 2 });

    /// Convert eight host-order hexadecimal groups to an IPv6 address.
    pub fn fromWords(words: [8]u16) Address {
        var address: Address = .{};
        for (words, 0..) |word, i| mem.writeInt(u16, address.bytes[2 * i ..][0..2], word, .big);
        return address;
    }

    /// Compare all 128 bits without consulting an interface.
    pub fn eql(self: Address, other: Address) bool {
        return mem.eql(u8, &self.bytes, &other.bytes);
    }

    /// Test for the unspecified address.
    pub fn isAny(self: Address) bool {
        return self.eql(.any);
    }

    /// Test for loopback.
    pub fn isLoopback(self: Address) bool {
        return self.eql(.loopback);
    }

    /// Match the link-local unicast prefix fe80::/10.
    pub fn isLinkLocal(self: Address) bool {
        return self.bytes[0] == 0xfe and self.bytes[1] & 0xc0 == 0x80;
    }

    /// Check the multicast prefix before reading the scope.
    pub fn isMulticast(self: Address) bool {
        return self.bytes[0] == 0xff;
    }

    /// Link-local unicast and interface- or link-local multicast need a zone.
    pub fn scoped(self: Address) bool {
        return self.isLinkLocal() or (self.isMulticast() and self.bytes[1] & 0x0f <= 2);
    }

    /// Return the embedded IPv4 address only for ::ffff:0:0/96.
    pub fn mapped(self: Address) ?u32 {
        if (!mem.eql(u8, self.bytes[0..10], any.bytes[0..10]) or
            self.bytes[10] != 0xff or self.bytes[11] != 0xff) return null;
        return mem.readInt(u32, self.bytes[12..16], .big);
    }

    /// IPv4-mapped addresses are socket representations, never IPv6 peers.
    pub fn wireUnicast(self: Address) bool {
        return !self.isAny() and !self.isLoopback() and !self.isMulticast() and self.mapped() == null;
    }

    /// Match an arbitrary network prefix, including partial final octets.
    pub fn matches(self: Address, prefix: Address, bits: u8) bool {
        if (bits > 128) return false;
        const whole = bits / 8;
        const rem: u3 = @truncate(bits);
        if (!mem.eql(u8, self.bytes[0..whole], prefix.bytes[0..whole])) return false;
        if (rem == 0) return true;
        const mask = @as(u8, 0xff) << (0 -% rem);
        return (self.bytes[whole] ^ prefix.bytes[whole]) & mask == 0;
    }

    /// Multicast group receiving solicitations for a unicast address.
    pub fn solicitedNode(self: Address) Address {
        var group = fromWords(.{ 0xff02, 0, 0, 0, 0, 1, 0xff00, 0 });
        @memcpy(group.bytes[13..16], self.bytes[13..16]);
        return group;
    }
};

test "IPv6 address wire order, prefix boundaries, scope and multicast groups" {
    const t = std.testing;
    try t.expectEqual(16, @sizeOf(Address));
    const addr = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0xabcd, 0x1234 });
    try t.expect(addr.isLinkLocal() and addr.scoped() and addr.wireUnicast());
    try t.expect(addr.solicitedNode().eql(.fromWords(.{ 0xff02, 0, 0, 0, 0, 1, 0xffcd, 0x1234 })));
    try t.expect(addr.matches(.any, 0) and addr.matches(addr, 128) and !addr.matches(addr, 129));
    for (0..128) |i| {
        var other = addr;
        other.bytes[i / 8] ^= @as(u8, 0x80) >> @intCast(i % 8);
        try t.expect(addr.matches(other, @intCast(i)));
        try t.expect(!addr.matches(other, @intCast(i + 1)));
    }
    const mapped = Address.fromWords(.{ 0, 0, 0, 0, 0, 0xffff, 0x7f00, 1 });
    try t.expectEqual(0x7f000001, mapped.mapped().?);
    try t.expect(!mapped.wireUnicast() and !Address.loopback.wireUnicast());
    try t.expect(Address.all_nodes.scoped() and !Address.loopback.scoped());
}
