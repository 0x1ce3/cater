//! Layer 0 Linux route netlink wire formats. Headers are native-endian,
//! IP octets are in network order and records are aligned to four bytes.
//! Iterators borrow the caller's immutable bytes, including unaligned input.

const std = @import("std");
const p = @import("posix.zig");

/// Linux sockaddr_nl. Port zero designates the kernel on send.
pub const Address = extern struct {
    family: u16 = p.AF_NETLINK,
    pad: u16 = 0,
    port: u32 = 0,
    groups: u32 = 0,
};

/// Linux nlmsghdr. The message length excludes final alignment padding.
pub const Header = extern struct {
    len: u32 = @sizeOf(Header),
    kind: Kind,
    flags: u16 = 0,
    seq: u32 = 0,
    port: u32 = 0,

    /// Request a kernel operation.
    pub const request = 1;
    /// Additional messages follow in the same transaction.
    pub const multi = 2;
    /// Request a success acknowledgment for a single operation.
    pub const ack = 4;
    /// Ask for a complete table dump (ROOT | MATCH).
    pub const dump = 0x300;
};

/// Linux NLMSG and RTM values. Unknown operations remain representable.
pub const Kind = enum(u16) {
    noop = 1,
    failure = 2,
    done = 3,
    new_link = 16,
    del_link = 17,
    get_link = 18,
    set_link = 19,
    new_address = 20,
    del_address = 21,
    get_address = 22,
    new_route = 24,
    del_route = 25,
    get_route = 26,
    new_neighbor = 28,
    del_neighbor = 29,
    get_neighbor = 30,
    _,
};

/// Linux ifinfomsg followed by IFLA attributes.
pub const Link = extern struct {
    family: u8 = 0,
    pad: u8 = 0,
    hardware: u16 = 0,
    index: i32 = 0,
    flags: u32 = 0,
    change: u32 = 0,

    /// Supported IFLA attributes.
    pub const Attr = enum(u16) { mac = 1, broadcast = 2, name = 3, mtu = 4, stats = 7, queue_length = 13, state = 16, stats64 = 23, carrier = 33, _ };
};

/// Linux ifaddrmsg followed by IFA attributes.
pub const InterfaceAddress = extern struct {
    family: u8 = 0,
    bits: u8 = 0,
    flags: u8 = 0,
    scope: u8 = 0,
    index: u32 = 0,

    /// Supported IFA attributes.
    pub const Attr = enum(u16) { address = 1, local = 2, label = 3, broadcast = 4, cache_info = 6, flags = 8, _ };
};

/// Linux rtmsg followed by RTA attributes.
pub const Route = extern struct {
    family: u8 = 0,
    bits: u8 = 0,
    source_bits: u8 = 0,
    tos: u8 = 0,
    table: u8 = 0,
    protocol: u8 = 0,
    scope: u8 = 0,
    kind: RouteKind = .unspecified,
    flags: u32 = 0,

    /// Linux RTN values used by route lookups and dumps.
    pub const RouteKind = enum(u8) { unspecified = 0, unicast = 1, local = 2, broadcast = 3, multicast = 5, _ };

    /// Supported RTA attributes.
    pub const Attr = enum(u16) { destination = 1, source = 2, input = 3, output = 4, gateway = 5, metric = 6, preferred_source = 7, table = 15, _ };
};

/// Linux ndmsg followed by NDA attributes.
pub const Neighbor = extern struct {
    family: u8 = 0,
    pad: u8 = 0,
    reserved: u16 = 0,
    index: i32 = 0,
    state: u16 = 0,
    flags: u8 = 0,
    kind: u8 = 0,

    /// Supported NDA attributes.
    pub const Attr = enum(u16) { destination = 1, mac = 2, _ };
};

/// A Linux route attribute header. Its length includes these four bytes.
pub const AttrHeader = extern struct { len: u16, kind: u16 };

/// A bounded, possibly unaligned record and its payload.
pub fn Record(comptime H: type) type {
    return struct {
        header: H,
        bytes: []const u8,

        /// Copy a complete fixed-size payload prefix.
        pub fn value(self: @This(), comptime T: type) error{InvalidArgument}!T {
            if (self.bytes.len < @sizeOf(T)) return error.InvalidArgument;
            return std.mem.bytesToValue(T, self.bytes[0..@sizeOf(T)]);
        }

        /// Read attributes after the fixed body, including its alignment.
        pub fn attributes(self: @This(), comptime T: type) error{InvalidArgument}!Attributes {
            const offset = std.mem.alignForward(usize, @sizeOf(T), 4);
            if (self.bytes.len < offset) return error.InvalidArgument;
            return .{ .rest = self.bytes[offset..] };
        }
    };
}

fn Iterator(comptime H: type) type {
    return struct {
        rest: []const u8,

        /// Consume a complete record. The last record can omit padding.
        pub fn next(self: *@This()) error{InvalidArgument}!?Record(H) {
            const bytes = self.rest;
            if (bytes.len == 0) return null;
            if (bytes.len < @sizeOf(H)) return error.InvalidArgument;
            const h = std.mem.bytesToValue(H, bytes[0..@sizeOf(H)]);
            if (h.len < @sizeOf(H) or h.len > bytes.len) return error.InvalidArgument;
            const end = std.mem.alignForward(usize, h.len, 4);
            self.rest = bytes[@min(end, bytes.len)..];
            return .{ .header = h, .bytes = bytes[@sizeOf(H)..h.len] };
        }
    };
}

/// Iterate top-level messages within a received datagram.
pub const Messages = Iterator(Header);
/// Iterate attributes within a route, address, neighbor or interface.
pub const Attributes = Iterator(AttrHeader);

test "route netlink wire layout and unaligned messages preserve sender fields" {
    const t = std.testing;
    try t.expectEqual(12, @sizeOf(Address));
    try t.expectEqual(16, @sizeOf(Header));
    try t.expectEqual(16, @sizeOf(Link));
    try t.expectEqual(8, @sizeOf(InterfaceAddress));
    try t.expectEqual(12, @sizeOf(Route));
    try t.expectEqual(12, @sizeOf(Neighbor));
    try t.expectEqual(4, @sizeOf(AttrHeader));
    var bytes: [40]u8 = @splat(0);
    const header: Header = .{ .len = 17, .kind = .get_link, .seq = 18, .port = 31 };
    @memcpy(bytes[1..17], std.mem.asBytes(&header));
    @memcpy(bytes[21..37], std.mem.asBytes(&header));
    var it: Messages = .{ .rest = bytes[1..38] };
    try t.expectEqual(header, (try it.next()).?.header);
    const last = (try it.next()).?;
    try t.expectEqual(1, last.bytes.len);
    try t.expectError(error.InvalidArgument, last.value(Link));
    try t.expectError(error.InvalidArgument, last.attributes(Link));
    try t.expect(try it.next() == null);
    for (1..17) |n| {
        var short: Messages = .{ .rest = bytes[1..][0..n] };
        try t.expectError(error.InvalidArgument, short.next());
    }
    var bad: Attributes = .{ .rest = &.{ 0, 0, 0, 0 } };
    try t.expectError(error.InvalidArgument, bad.next());
}
