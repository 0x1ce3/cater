//! Layer 3 IPv6 header and upper-layer checksum helpers. All views borrow
//! one MTU-bounded frame. The interface mutex protects its reusable buffers.
const std = @import("std");
const mem = std.mem;
const device = @import("../../drivers/net/device.zig");
const Address = @import("cater_abi").ipv6.Address;

/// Octet offset of the upper-layer header in a plain IPv6 Ethernet frame.
pub const start = @import("../ip_address.zig").ipv6_payload_start;

/// Read a network-order field after validating the containing record.
pub fn get16(data: []const u8) u16 {
    return mem.readInt(u16, data[0..2], .big);
}

/// Store a network-order field in a bounded frame.
pub fn put16(data: []u8, value: u16) void {
    mem.writeInt(u16, data[0..2], value, .big);
}

fn sum(bytes: []const u8) u32 {
    var result: u32 = 0;
    var remaining = bytes;
    while (remaining.len >= 2) : (remaining = remaining[2..]) result += get16(remaining);
    if (remaining.len != 0) result += @as(u32, remaining[0]) << 8;
    return result;
}

/// IPv6 pseudo-header checksum for a single non-jumbo upper-layer packet.
pub fn checksum(src: Address, dst: Address, proto: u8, payload: []const u8) u16 {
    var value = sum(&src.bytes) + sum(&dst.bytes) + proto + @as(u32, @intCast(payload.len)) + sum(payload);
    while (value > 0xffff) value = (value >> 16) + (value & 0xffff);
    return ~@as(u16, @intCast(value));
}

/// Parsed IPv6 header. Extension headers are skipped only when all
/// options are known or explicitly permit a receiver to skip them.
pub const Packet = struct {
    src: Address,
    dst: Address,
    traffic: u8,
    hops: u8,
    proto: u8,
    alert: bool,
    body: []const u8,

    /// Validate the packet length and a bounded chain of optional headers.
    /// Fragments and routing headers are not supported by this endpoint.
    pub fn parse(ip: []const u8) ?Packet {
        // RFC 8200 permits hop limit zero at the destination. This host
        // does not forward. Discovery validates its own required hop limit.
        if (ip.len < 40 or ip[0] >> 4 != 6) return null;
        const length = get16(ip[4..]);
        if (length > 1460 or length > ip.len - 40) return null;
        var body = ip[40..][0..length];
        var proto = ip[6];
        var depth: usize = 0;
        var router_alert: ?u16 = null;
        while (proto == 0 or proto == 60) {
            if (body.len < 8 or depth == 2 or (proto == 0 and depth != 0)) return null;
            const size = (@as(usize, body[1]) + 1) * 8;
            if (size > body.len) return null;
            var opts = body[2..size];
            while (opts.len != 0) {
                if (opts[0] == 0) {
                    opts = opts[1..];
                    continue;
                }
                if (opts.len < 2 or opts[1] > opts.len - 2 or opts[0] & 0xc0 != 0) return null;
                if (proto == 0 and opts[0] == 5) {
                    if (opts[1] != 2 or router_alert != null or (size - opts.len) % 2 != 0) return null;
                    router_alert = get16(opts[2..]);
                }
                opts = opts[2 + @as(usize, opts[1]) ..];
            }
            depth += 1;
            proto = body[0];
            body = body[size..];
        }
        if (proto != 6 and proto != 17 and proto != 58) return null;
        return .{
            .src = .{ .bytes = ip[8..24].* },
            .dst = .{ .bytes = ip[24..40].* },
            .traffic = @truncate(get16(ip) >> 4),
            .hops = ip[7],
            .proto = proto,
            .alert = router_alert == 0,
            .body = body,
        };
    }
};

/// Write Ethernet and IPv6 headers around an existing payload.
pub fn header(out: *device.Frame, mac: device.Mac, next: device.Mac, src: Address, dst: Address, proto: u8, hops: u8, traffic: u8, len: usize) usize {
    out[0..6].* = next;
    out[6..12].* = mac;
    put16(out[12..], 0x86dd);
    const ip = out[14..start];
    put16(ip, 0x6000 | (@as(u16, traffic) << 4));
    put16(ip[2..], 0);
    put16(ip[4..], @intCast(len));
    ip[6] = proto;
    ip[7] = hops;
    ip[8..24].* = src.bytes;
    ip[24..40].* = dst.bytes;
    return start + len;
}

test "IPv6 packet lengths, traffic class and router alert validation" {
    const t = std.testing;
    var frame: device.Frame = @splat(0);
    const end = header(&frame, @splat(2), @splat(4), .loopback, .all_nodes, 0, 1, 0x2a, 16);
    frame[start..][0..8].* = .{ 58, 0, 5, 2, 0, 0, 1, 0 };
    const packet = Packet.parse(frame[14..end]).?;
    try t.expect(packet.alert and packet.proto == 58 and packet.traffic == 0x2a);
    try t.expect(packet.src.isLoopback() and packet.dst.eql(.all_nodes));
    try t.expectEqual(8, packet.body.len);
    frame[21] = 0;
    try t.expectEqual(0, Packet.parse(frame[14..end]).?.hops);
    for (14..end) |n| try t.expect(Packet.parse(frame[14..n]) == null);
    for ([_]u8{ 0, 43, 44 }) |proto| {
        frame[start] = proto;
        try t.expect(Packet.parse(frame[14..end]) == null);
    }
    frame[start] = 17;
    frame[start + 3] = 255;
    try t.expect(Packet.parse(frame[14..end]) == null);
    frame[start + 2] = 0x81;
    frame[start + 3] = 2;
    try t.expect(Packet.parse(frame[14..end]) == null);
}

test "duplicate or misaligned Router Alerts cannot qualify a listener query" {
    const t = std.testing;
    var frame: device.Frame = @splat(0);
    const end = header(&frame, @splat(2), @splat(4), .loopback, .all_nodes, 0, 1, 0, 24);
    frame[start..][0..10].* = .{ 58, 1, 5, 2, 0, 1, 5, 2, 0, 0 };
    try t.expect(Packet.parse(frame[14..end]) == null);
    frame[start..][0..10].* = .{ 58, 1, 0, 5, 2, 0, 0, 0, 0, 0 };
    try t.expect(Packet.parse(frame[14..end]) == null);
    frame[start..][0..10].* = .{ 58, 1, 5, 2, 0, 1, 0, 0, 0, 0 };
    try t.expect(!Packet.parse(frame[14..end]).?.alert);
}
