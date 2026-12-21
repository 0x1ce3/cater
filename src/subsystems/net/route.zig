//! Layer 3 per-packet link selection. Callers hold the network mutex
//! while comparing live lease and advertisement data. Ordered candidates
//! make equal-prefix decisions stable without retaining a packet pointer.

const std = @import("std");
const links = @import("../../abi/net_link.zig");
const Address6 = @import("../../abi/ipv6.zig").Address;
const ip4 = @import("ip_address.zig");
const groups = @import("ip_group.zig");
const Ip = @import("tcp_table.zig").Ip;
const Config = @import("autoconf.zig").Config;

/// Route data borrowed from a single adapter during selection.
pub const Link = struct {
    index: u32,
    address: u32,
    mask: u32,
    gateway: u32,
    ipv6: *const @import("../../abi/native.zig").Ipv6Info,

    fn owns(self: Link, ip: Ip) bool {
        return switch (ip) {
            .v4 => |target| target != 0 and target == self.address,
            .v6 => |target| !target.isLoopback() and @import("autoconf.zig").ownsAddress(self.ipv6, target),
        };
    }

    fn match(self: Link, target: Ip) u8 {
        if (self.owns(target)) return 255;
        switch (target) {
            .v4 => |ip| {
                if (self.address == 0) return 0;
                if (groups.multicast(ip) or ip == 0xffffffff) return 1;
                if (self.mask != 0 and (ip ^ self.address) & self.mask == 0)
                    return 1 + @as(u8, @popCount(self.mask));
                return @intFromBool(self.gateway != 0);
            },
            .v6 => |ip| {
                const info = self.ipv6;
                if (info.link_state != .preferred) return 0;
                if (ip.isLinkLocal() or ip.isMulticast()) return 1;
                if (info.global_state != .preferred and info.global_state != .deprecated) return 0;
                if (info.prefix_len != 0 and ip.matches(info.prefix, info.prefix_len)) return 1 + info.prefix_len;
                return @intFromBool(!info.router.isAny());
            },
        }
    }
};

/// Zero imposes no interface restriction. Explicit constraints must agree.
pub fn combine(first: u32, second: u32) !u32 {
    if (first != 0 and second != 0 and first != second) return error.InvalidArgument;
    return if (first != 0) first else second;
}

/// Identify a host-local loopback address independently of any link.
pub fn loopback(ip: Ip) bool {
    return switch (ip) {
        .v4 => |a| ip4.loopback(a),
        .v6 => |a| a.isLoopback(),
    };
}

fn any(ip: Ip) bool {
    return switch (ip) {
        .v4 => |a| a == 0 or groups.multicast(a) or a == 0xffffffff,
        .v6 => |a| a.isAny() or a.isMulticast(),
    };
}

/// Choose a physical adapter for the link protocol. Local traffic still
/// passes through that adapter's software path without a device submission.
/// An unconfigured or missing route is diagnosed by the selected stack.
pub fn select(candidates: []const Link, fixed: u32, source: Ip, target: Ip) !u32 {
    if (fixed != 0 and fixed != links.loopback and links.slotForIndex(fixed) == null) return error.NoDevice;
    if (loopback(target) or (loopback(source) and any(target))) {
        if (fixed != 0 and fixed != links.loopback) return error.NoDevice;
        return links.ethernet;
    }
    var best: ?u32 = null;
    var score: u8 = 0;
    var present = fixed == 0 or fixed == links.loopback;
    for (candidates) |link| {
        if (fixed != 0 and fixed != links.loopback and fixed != link.index) continue;
        present = true;
        if (!any(source) and !loopback(source) and !link.owns(source)) {
            if (source != .v4 or !groups.broadcast(source.v4, link.address, link.mask)) continue;
        }
        const value = link.match(target);
        if (fixed == links.loopback and value != 255 and !any(target)) continue;
        if (best == null or value > score) {
            best = link.index;
            score = value;
        }
    }
    if (!present) return error.NoDevice;
    if (best) |index| return index;
    if (fixed == links.loopback and !any(target)) return error.NetworkUnreachable;
    if (candidates.len == 0 and any(source)) return links.ethernet;
    return error.AddressNotAvailable;
}

test "route constraints select a source, longest prefix, stable default or loopback" {
    const t = std.testing;
    const zero: Ip = .{ .v4 = 0 };
    const dest: Ip = .{ .v4 = 0x0a2a0102 };
    const off_link: Ip = .{ .v4 = 0xc0000201 };
    const source: Ip = .{ .v4 = 0x0a2a0164 };
    const config: Config = .{};
    var candidates = [_]Link{
        .{ .index = 1, .address = 0x0a00020f, .mask = 0xff000000, .gateway = 0x0a000202, .ipv6 = &config.info },
        .{ .index = 3, .address = source.v4, .mask = 0xffff0000, .gateway = dest.v4, .ipv6 = &config.info },
    };
    try t.expectEqual(1, try select(&candidates, 0, zero, off_link));
    try t.expectEqual(3, try select(&candidates, 0, zero, dest));
    try t.expectEqual(3, try select(&candidates, 0, source, off_link));
    try t.expectEqual(3, try select(&candidates, 0, zero, source));
    try t.expectEqual(1, try select(&candidates, 1, zero, dest));
    try t.expectEqual(1, try select(&candidates, 2, zero, .{ .v4 = 0x7f010203 }));
    try t.expectError(error.AddressNotAvailable, select(&candidates, 1, source, dest));
    try t.expectError(error.NetworkUnreachable, select(&candidates, 2, zero, dest));
    try t.expectError(error.NoDevice, select(&candidates, 4, zero, dest));
    try t.expectError(error.InvalidArgument, combine(1, 3));
    candidates[0].gateway = 0;
    try t.expectEqual(3, try select(&candidates, 0, zero, off_link));
    try t.expectEqual(1, try select(&.{}, 0, zero, .{ .v4 = 0x7f000001 }));
    try t.expectError(error.NoDevice, select(&.{}, 1, zero, dest));
}

test "IPv6 routes follow on-link prefixes, exact ownership and router expiry" {
    const t = std.testing;
    const zero: Ip = .{ .v6 = .any };
    const first: Address6 = .fromWords(.{ 0x2001, 0xdb8, 1, 1, 0, 0, 0, 2 });
    const second: Address6 = .fromWords(.{ 0x2001, 0xdb8, 2, 1, 0, 0, 0, 2 });
    var a: Config = .{ .info = .{ .global = first, .global_state = .preferred, .link_state = .preferred, .prefix = first, .prefix_len = 64, .router = .fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 1 }) } };
    var b = a;
    b.info.global = second;
    b.info.prefix = second;
    const candidates = [_]Link{
        .{ .index = 1, .address = 0, .mask = 0, .gateway = 0, .ipv6 = &a.info },
        .{ .index = 3, .address = 0, .mask = 0, .gateway = 0, .ipv6 = &b.info },
    };
    const remote: Ip = .{ .v6 = .fromWords(.{ 0x2001, 0xdb8, 3, 0, 0, 0, 0, 3 }) };
    var neighbor = second;
    neighbor.bytes[15] = 3;
    try t.expectEqual(3, try select(&candidates, 0, zero, .{ .v6 = neighbor }));
    try t.expectEqual(3, try select(&candidates, 0, .{ .v6 = second }, remote));
    try t.expectEqual(1, try select(&candidates, 0, zero, remote));
    a.info.router = .any;
    try t.expectEqual(3, try select(&candidates, 0, zero, remote));
    b.info.global_state = .duplicate;
    try t.expectError(error.AddressNotAvailable, select(&candidates, 0, .{ .v6 = second }, remote));
}
