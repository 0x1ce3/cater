//! Layer 3 UDP socket policy and ancillary data conversion. The socket
//! lock protects settings. Send and receive use immutable per-call copies,
//! so neither user pointers nor borrowed control buffers reach a queue.

const std = @import("std");
const mem = std.mem;
const abi = @import("../../abi/posix.zig");
const native = @import("../../abi/native.zig");
const links = @import("../../abi/net_link.zig");
const udp = @import("udp.zig");
const udp6 = @import("udp6.zig");
const cmsg = abi.cmsg;

/// Bound the kernel copy of a caller-supplied control list.
pub const max_send = 256;
/// Maximum space for every supported receive record, including padding.
pub const max_receive = cmsg.space(abi.Timespec) + cmsg.space(abi.InPktInfo) + cmsg.space(i32) + cmsg.space(u8) + cmsg.space(abi.SockAddrIn) + cmsg.space(u32);

/// Maximum space for IPv6 records including a full destination address.
pub const max_receive6 = cmsg.space(abi.Timespec) + cmsg.space(abi.In6PktInfo) + 2 * cmsg.space(i32) + cmsg.space(abi.SockAddrIn6) + cmsg.space(u32);

/// UDP options recognized at the IP and socket levels.
pub const Option = enum {
    ttl,
    hops6,
    traffic6,
    tos,
    packet_info,
    receive_ttl,
    receive_tos,
    original_address,
    overflow,
    timestamp,
    timestamp_ns,
    timestamp_new,
    timestamp_ns_new,

    /// Recognize only controls defined for this address family.
    pub fn lookup6(level: u64, name: u64) ?Option {
        if (level == abi.SOL_SOCKET) return lookup(level, name);
        if (level != abi.IPPROTO_IPV6) return null;
        return switch (name) {
            abi.IPV6_UNICAST_HOPS => .hops6,
            abi.IPV6_TCLASS => .traffic6,
            abi.IPV6_RECVPKTINFO => .packet_info,
            abi.IPV6_RECVHOPLIMIT => .receive_ttl,
            abi.IPV6_RECVTCLASS => .receive_tos,
            abi.IPV6_RECVORIGDSTADDR => .original_address,
            else => null,
        };
    }

    /// Match both the option level and its full number before accessing memory.
    pub fn lookup(level: u64, name: u64) ?Option {
        return switch (level) {
            abi.IPPROTO_IP => switch (name) {
                abi.IP_TTL => .ttl,
                abi.IP_TOS => .tos,
                abi.IP_PKTINFO => .packet_info,
                abi.IP_RECVTTL => .receive_ttl,
                abi.IP_RECVTOS => .receive_tos,
                abi.IP_RECVORIGDSTADDR => .original_address,
                else => null,
            },
            abi.SOL_SOCKET => switch (name) {
                abi.SO_RXQ_OVFL => .overflow,
                abi.SO_TIMESTAMP => .timestamp,
                abi.SO_TIMESTAMPNS => .timestamp_ns,
                abi.SO_TIMESTAMP_NEW => .timestamp_new,
                abi.SO_TIMESTAMPNS_NEW => .timestamp_ns_new,
                else => null,
            },
            else => null,
        };
    }
};

/// Settings shared by all descriptors for one open socket.
pub const Options = struct {
    tx: udp.Transmit = .{},
    hops6: ?u8 = null,
    traffic6: u8 = 0,
    packet_info: bool = false,
    receive_ttl: bool = false,
    receive_tos: bool = false,
    original_address: bool = false,
    overflow: bool = false,
    timestamp: ?Option = null,

    /// A negative-one TTL resets the route default. Timestamp modes are exclusive.
    pub fn set(self: *Options, option: Option, val: i32) error{InvalidArgument}!void {
        switch (option) {
            .hops6 => self.hops6 = if (val == -1) null else std.math.cast(u8, val) orelse return error.InvalidArgument,
            .traffic6 => self.traffic6 = if (val == -1) 0 else std.math.cast(u8, val) orelse return error.InvalidArgument,
            .ttl => self.tx.ttl = if (val == -1) (udp.Transmit{}).ttl else try ttl(val),
            .tos => self.tx.tos = @truncate(@as(u32, @bitCast(val))),
            .packet_info => self.packet_info = val != 0,
            .receive_ttl => self.receive_ttl = val != 0,
            .receive_tos => self.receive_tos = val != 0,
            .original_address => self.original_address = val != 0,
            .overflow => self.overflow = val != 0,
            else => self.timestamp = if (val == 0) null else option,
        }
    }

    /// Read a single integer option from this snapshot.
    pub fn get(self: Options, option: Option) i32 {
        return switch (option) {
            .hops6 => self.hops6 orelse 64,
            .traffic6 => self.traffic6,
            .ttl => self.tx.ttl,
            .tos => self.tx.tos,
            .packet_info => @intFromBool(self.packet_info),
            .receive_ttl => @intFromBool(self.receive_ttl),
            .receive_tos => @intFromBool(self.receive_tos),
            .original_address => @intFromBool(self.original_address),
            .overflow => @intFromBool(self.overflow),
            else => @intFromBool(self.timestamp == option),
        };
    }

    /// Apply per-message overrides without mutating the socket or binding a port.
    pub fn transmit(self: Options, bytes: []const u8) !udp.Transmit {
        var result = self.tx;
        var reader = cmsg.Reader{ .remaining = bytes };
        while (try reader.next()) |record| {
            if (record.level != abi.IPPROTO_IP) return error.InvalidArgument;
            switch (record.kind) {
                abi.IP_TTL => result.ttl = try ttl(try record.value(i32)),
                abi.IP_TOS => {
                    const val: i32 = if (record.data.len == 1) record.data[0] else try record.value(i32);
                    result.tos = std.math.cast(u8, val) orelse return error.InvalidArgument;
                },
                abi.IP_PKTINFO => {
                    const info = try record.value(abi.InPktInfo);
                    if (info.ipi_ifindex < 0 or info.ipi_ifindex > links.capacity + 1) return error.NoDevice;
                    result.ifindex = info.ipi_ifindex;
                    result.source = mem.bigToNative(u32, info.ipi_spec_dst);
                },
                else => return error.InvalidArgument,
            }
        }
        return result;
    }

    /// Encode in Linux receive order using the original packet arrival time.
    pub fn receive(self: Options, metadata: udp.Metadata, origin_us: u64, buffer: []u8) cmsg.Writer {
        var out = self.socketControls(metadata.arrival_us, metadata.overflows, origin_us, buffer);
        if (self.packet_info) {
            const addr = mem.nativeToBig(u32, metadata.destination);
            const info = abi.InPktInfo{ .ipi_ifindex = metadata.ifindex, .ipi_spec_dst = if (metadata.local_ip != 0) mem.nativeToBig(u32, metadata.local_ip) else addr, .ipi_addr = addr };
            out.append(abi.IPPROTO_IP, abi.IP_PKTINFO, mem.asBytes(&info));
        }
        if (self.receive_ttl) {
            const value: i32 = metadata.ttl;
            out.append(abi.IPPROTO_IP, abi.IP_TTL, mem.asBytes(&value));
        }
        if (self.receive_tos) out.append(abi.IPPROTO_IP, abi.IP_TOS, mem.asBytes(&metadata.tos));
        if (self.original_address) {
            const addr = abi.SockAddrIn.init(metadata.destination, metadata.port);
            out.append(abi.IPPROTO_IP, abi.IP_ORIGDSTADDR, mem.asBytes(&addr));
        }
        return out;
    }

    fn socketControls(self: Options, arrival_us: u64, overflows: u32, origin_us: u64, buffer: []u8) cmsg.Writer {
        var out = cmsg.Writer{ .bytes = buffer };
        if (self.timestamp) |stamp| {
            const tv = abi.Timeval.fromMicros(origin_us +| arrival_us);
            const ts = abi.Timespec{ .tv_sec = tv.tv_sec, .tv_nsec = tv.tv_usec * 1000 };
            switch (stamp) {
                .timestamp => out.append(abi.SOL_SOCKET, abi.SCM_TIMESTAMP, mem.asBytes(&tv)),
                .timestamp_ns => out.append(abi.SOL_SOCKET, abi.SCM_TIMESTAMPNS, mem.asBytes(&ts)),
                .timestamp_new => out.append(abi.SOL_SOCKET, abi.SO_TIMESTAMP_NEW, mem.asBytes(&tv)),
                .timestamp_ns_new => out.append(abi.SOL_SOCKET, abi.SO_TIMESTAMPNS_NEW, mem.asBytes(&ts)),
                else => unreachable,
            }
        }
        if (self.overflow and overflows != 0) {
            out.append(abi.SOL_SOCKET, abi.SO_RXQ_OVFL, mem.asBytes(&overflows));
        }
        return out;
    }

    /// Apply RFC 3542 overrides to one datagram. No control pointer escapes.
    pub fn transmit6(self: Options, bytes: []const u8) !udp6.Transmit {
        var result = udp6.Transmit{ .traffic = self.traffic6, .unicast_hops = self.hops6 };
        var reader = cmsg.Reader{ .remaining = bytes };
        while (try reader.next()) |record| {
            if (record.level != abi.IPPROTO_IPV6) return error.InvalidArgument;
            switch (record.kind) {
                abi.IPV6_HOPLIMIT => {
                    const value = try record.value(i32);
                    result.hops = if (value == -1) null else std.math.cast(u8, value) orelse return error.InvalidArgument;
                },
                abi.IPV6_TCLASS => {
                    const value = try record.value(i32);
                    result.traffic = if (value == -1) 0 else std.math.cast(u8, value) orelse return error.InvalidArgument;
                },
                abi.IPV6_PKTINFO => {
                    const info = try record.value(abi.In6PktInfo);
                    if (info.ipi6_ifindex > links.capacity + 1) return error.NoDevice;
                    result.index = info.ipi6_ifindex;
                    result.source = info.ipi6_addr;
                },
                else => return error.InvalidArgument,
            }
        }
        return result;
    }

    /// IPv6 hop limit and traffic class use signed 32-bit records.
    pub fn receive6(self: Options, metadata: udp6.Metadata, origin_us: u64, buffer: []u8) cmsg.Writer {
        var out = self.socketControls(metadata.arrival_us, metadata.overflows, origin_us, buffer);
        if (self.packet_info) {
            const info = abi.In6PktInfo{ .ipi6_ifindex = @intCast(metadata.ifindex), .ipi6_addr = metadata.destination };
            out.append(abi.IPPROTO_IPV6, abi.IPV6_PKTINFO, mem.asBytes(&info));
        }
        if (self.receive_ttl) {
            const value: i32 = metadata.hops;
            out.append(abi.IPPROTO_IPV6, abi.IPV6_HOPLIMIT, mem.asBytes(&value));
        }
        if (self.receive_tos) {
            const value: i32 = metadata.traffic;
            out.append(abi.IPPROTO_IPV6, abi.IPV6_TCLASS, mem.asBytes(&value));
        }
        if (self.original_address) {
            const zone: u32 = if (!metadata.destination.scoped()) 0 else if (metadata.destination.isLinkLocal() and metadata.link != 0) metadata.link else @intCast(metadata.ifindex);
            const addr = abi.SockAddrIn6.init(metadata.destination, metadata.port, zone);
            out.append(abi.IPPROTO_IPV6, abi.IPV6_ORIGDSTADDR, mem.asBytes(&addr));
        }
        return out;
    }

    fn ttl(val: i32) error{InvalidArgument}!u8 {
        if (val < 1 or val > 255) return error.InvalidArgument;
        return @intCast(val);
    }
};

test "UDP control overrides are local and require valid send values" {
    const t = std.testing;
    var options = Options{};
    try options.set(.ttl, 79);
    try options.set(.tos, 32);
    try t.expectError(error.InvalidArgument, options.set(.ttl, 0));
    try t.expectError(error.InvalidArgument, options.set(.ttl, 256));
    var bytes: [max_send]u8 = undefined;
    var writer = cmsg.Writer{ .bytes = &bytes };
    const info = abi.InPktInfo{ .ipi_ifindex = native.ethernet_index, .ipi_spec_dst = mem.nativeToBig(u32, 0x0a00020f) };
    const hop: i32 = 3;
    writer.append(0, abi.IP_PKTINFO, mem.asBytes(&info));
    writer.append(0, abi.IP_TTL, mem.asBytes(&hop));
    writer.append(0, abi.IP_TOS, &.{0x80});
    try t.expectEqual(udp.Transmit{ .ttl = 3, .tos = 128, .source = 0x0a00020f, .ifindex = native.ethernet_index }, try options.transmit(bytes[0..writer.used]));
    try t.expectEqual(udp.Transmit{ .ttl = 79, .tos = 32 }, options.tx);
    writer.append(0, abi.IP_TTL, &.{1});
    try t.expectError(error.InvalidArgument, options.transmit(bytes[0..writer.used]));
    try options.set(.ttl, -1);
    try t.expectEqual(64, options.get(.ttl));
}

test "UDP metadata uses native timestamps and TTL with network order destinations" {
    const t = std.testing;
    var options = Options{ .packet_info = true, .receive_tos = true, .receive_ttl = true };
    const metadata = udp.Metadata{ .arrival_us = 4_350_002, .ttl = 233, .tos = 222, .destination = 0x0a00020f };
    var buffer: [max_receive]u8 = undefined;
    try options.set(.timestamp, 1);
    try options.set(.timestamp_ns, 1);
    try t.expectEqual(0, options.get(.timestamp));
    const out = options.receive(metadata, 1_700_000_000_000_000, &buffer);
    try t.expectEqual(112, out.used);
    try t.expect(!out.truncated);
    var reader = cmsg.Reader{ .remaining = buffer[0..out.used] };
    const timestamp = (try reader.next()).?;
    try t.expectEqual(@as(i32, abi.SCM_TIMESTAMPNS), timestamp.kind);
    try t.expectEqual(abi.Timespec{ .tv_sec = 1_700_000_004, .tv_nsec = 350002000 }, try timestamp.value(abi.Timespec));
    const info = try (try reader.next()).?.value(abi.InPktInfo);
    try t.expectEqual(native.ethernet_index, info.ipi_ifindex);
    try t.expectEqualSlices(u8, &.{ 10, 0, 2, 15 }, mem.asBytes(&info.ipi_addr));
    try t.expectEqual(info.ipi_addr, info.ipi_spec_dst);
    try t.expectEqual(233, try (try reader.next()).?.value(i32));
    try t.expectEqual(222, try (try reader.next()).?.value(u8));
    try t.expect(try reader.next() == null);
    for (0..max_receive + 1) |capacity| {
        const short = options.receive(metadata, 1_700_000_000_000_000, buffer[0..capacity]);
        try t.expect(short.used <= capacity);
        try t.expectEqual(capacity < 105, short.truncated);
    }
    try options.set(.original_address, 1);
    try options.set(.overflow, 1);
    var overflow = metadata;
    overflow.port = 9867;
    overflow.overflows = 51;
    const full = options.receive(overflow, 0, &buffer);
    try t.expectEqual(max_receive, full.used);
    reader = .{ .remaining = &buffer };
    _ = try reader.next();
    try t.expectEqual(51, try (try reader.next()).?.value(u32));
    for (0..3) |_| _ = try reader.next();
    try t.expectEqual(abi.SockAddrIn.init(metadata.destination, 9867), try (try reader.next()).?.value(abi.SockAddrIn));
    try t.expect(try reader.next() == null);
}
