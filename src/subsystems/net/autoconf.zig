//! Layer 3 IPv6 stateless configuration and route selection. The interface
//! mutex serializes discovery, lifetime changes and address selection.
//! All deadlines are absolute microseconds on the uptime clock.
const std = @import("std");
const mem = std.mem;
const native = @import("../../abi/native.zig");
const Address = @import("../../abi/ipv6.zig").Address;
const Mac = @import("../../drivers/net/device.zig").Mac;
const neighbor = @import("neighbor.zig");
const second = 1_000_000;

fn read16(data: []const u8) u16 {
    return mem.readInt(u16, data[0..2], .big);
}

fn read32(data: []const u8) u32 {
    return mem.readInt(u32, data[0..4], .big);
}

fn expires(now: u64, lifetime: u32) u64 {
    if (lifetime == std.math.maxInt(u32)) return std.math.maxInt(u64);
    return now +| @as(u64, lifetime) * second;
}

/// A 64-bit modified EUI-64 interface identifier under the given prefix.
pub fn withMac(prefix: Address, mac: Mac) Address {
    var address = prefix;
    address.bytes[8..16].* = .{ mac[0] ^ 2, mac[1], mac[2], 0xff, 0xfe, mac[3], mac[4], mac[5] };
    return address;
}

/// Validate every TLV before applying any option or changing a lifetime.
/// Only link-layer options needed for this packet type are interpreted.
pub fn options(bytes: []const u8, kind: u8) !?Mac {
    var data = bytes;
    var result: ?Mac = null;
    while (data.len != 0) {
        if (data.len < 2 or data[1] == 0) return error.InvalidOption;
        const len = @as(usize, data[1]) * 8;
        if (len > data.len) return error.InvalidOption;
        if (data[0] == kind) {
            if (len != 8 or result != null or !neighbor.usable(data[2..8].*)) return error.InvalidOption;
            result = data[2..8].*;
        }
        data = data[len..];
    }
    return result;
}

/// One control message ready for transmission on this timer tick.
pub const Action = union(enum) {
    detect: Address,
    solicit_router,
    resolve: neighbor.Request,
};

/// Check live or copied IPv6 ownership using identical address-state rules.
pub fn ownsAddress(info: *const native.Ipv6Info, address: Address) bool {
    if (address.isLoopback()) return true;
    if (info.link_state != .preferred) return false;
    if (info.link.eql(address)) return true;
    return (info.global_state == .preferred or info.global_state == .deprecated) and info.global.eql(address);
}

/// One link-local and one SLAAC address per Ethernet interface. The
/// on-link prefix and the autonomous address have independent lifetimes.
pub const Config = struct {
    index: u32 = native.ethernet_index,
    info: native.Ipv6Info = .{},
    mac: Mac = @splat(0),
    cache: neighbor.Cache = .{},
    link_deadline: ?u64 = null,
    global_deadline: ?u64 = null,
    next_router: ?u64 = null,
    router_attempts: u8 = 0,

    /// Start duplicate address detection. Without a NIC only ::1 exists.
    pub fn start(self: *Config, mac: Mac, now: u64) void {
        if (!neighbor.usable(mac)) return;
        self.mac = mac;
        self.cache.random = .init(now ^ mem.readInt(u32, mac[2..6], .big));
        self.info.link = withMac(.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 0 }), mac);
        self.info.link_state = .tentative;
    }

    /// Tentative and duplicate addresses cannot accept normal traffic.
    pub fn owns(self: *const Config, address: Address) bool {
        return ownsAddress(&self.info, address);
    }

    /// Listen for duplicate detection probes on tentative addresses too.
    pub fn solicited(self: *const Config, group: Address) bool {
        return ((self.info.link_state == .tentative or self.info.link_state == .preferred) and
            self.info.link.solicitedNode().eql(group)) or
            (self.info.global_state != .absent and self.info.global_state != .duplicate and self.info.global.solicitedNode().eql(group));
    }

    /// A conflicting discovery packet disqualifies only a tentative address.
    pub fn conflict(self: *Config, target: Address) bool {
        if (self.info.link_state == .tentative and self.info.link.eql(target)) {
            self.info.link_state = .duplicate;
            self.next_router = null;
        } else if (self.info.global_state == .tentative and self.info.global.eql(target)) {
            self.info.global_state = .duplicate;
        } else return false;
        self.info.duplicates +%= 1;
        return true;
    }

    fn setPrefix(self: *Config, option: []const u8, now: u64) void {
        const bits = option[2];
        const flags = option[3];
        const valid = read32(option[4..]);
        const preferred = read32(option[8..]);
        const prefix = Address{ .bytes = option[16..32].* };
        if (bits == 0 or bits > 128 or prefix.isLinkLocal() or prefix.isMulticast()) return;
        const info = &self.info;
        if (flags & 0x80 != 0 and (info.prefix_until <= now or
            (bits == info.prefix_len and prefix.matches(info.prefix, bits))))
        {
            info.prefix_len = if (valid == 0) 0 else bits;
            info.prefix = if (valid == 0) .any else prefix;
            info.prefix_until = if (valid == 0) 0 else expires(now, valid);
        }
        if (flags & 0x40 == 0 or bits != 64 or preferred > valid or mem.allEqual(u8, prefix.bytes[0..8], 0)) return;
        const address = withMac(prefix, self.mac);
        const until = expires(now, valid);
        if (info.global_state == .absent or info.valid_until <= now) {
            if (valid == 0) return;
            info.global = address;
            info.global_state = .tentative;
            self.global_deadline = null;
            info.valid_until = until;
        } else {
            if (!info.global.eql(address)) return;
            // RFC 4862 section 5.5.3(e) limits unauthenticated attempts
            // to invalidate an assigned address immediately.
            const minimum = now +| (7200 * second);
            if (until > minimum or until > info.valid_until) {
                info.valid_until = until;
            } else if (info.valid_until > minimum) info.valid_until = minimum;
        }
        info.preferred_until = expires(now, preferred);
        if (info.global_state == .preferred or info.global_state == .deprecated)
            info.global_state = if (preferred == 0) .deprecated else .preferred;
    }

    /// Apply a checksum-verified ICMPv6 Router Advertisement from this link.
    pub fn advertise(self: *Config, src: Address, body: []const u8, now: u64) !void {
        if (!src.isLinkLocal() or body.len < 16 or body[0] != 134 or body[1] != 0 or
            self.info.link_state == .absent or self.info.link_state == .duplicate) return error.InvalidRouter;
        const sender = try options(body[16..], 1);
        const info = &self.info;
        if (sender) |mac| self.cache.learn(src, mac, now);
        info.advertisements +%= 1;
        const lifetime = read16(body[6..]);
        if (lifetime != 0) {
            if (info.router_until <= now or info.router.eql(src)) {
                info.router = src;
                info.router_until = expires(now, lifetime);
                self.next_router = null;
            }
        } else if (info.router.eql(src)) {
            info.router = .any;
            info.router_until = 0;
            self.router_attempts = 0;
            self.next_router = now +| 4 * second;
        }
        if (body[4] != 0) info.hops = body[4];
        const reach = read32(body[8..]);
        if (reach > 0 and reach <= 3_600_000) self.cache.reachable = @as(u64, reach) * 1000;
        const retransmit = read32(body[12..]);
        if (retransmit > 0) self.cache.retransmit = @as(u64, retransmit) * 1000;
        var opt = body[16..];
        while (opt.len != 0) {
            const size = @as(usize, opt[1]) * 8;
            switch (opt[0]) {
                3 => if (size == 32) self.setPrefix(opt[0..size], now),
                5 => if (size == 8) {
                    const mtu = read32(opt[4..]);
                    if (mtu >= 1280 and mtu <= 1500) info.mtu = @intCast(mtu);
                },
                25 => if (size >= 24 and opt[1] & 1 == 1) {
                    const dns = Address{ .bytes = opt[8..24].* };
                    const seconds = read32(opt[4..]);
                    if (dns.wireUnicast() and (info.dns_until <= now or info.dns.eql(dns))) {
                        info.dns = if (seconds == 0) .any else dns;
                        info.dns_until = if (seconds == 0) 0 else expires(now, seconds);
                    }
                },
                else => {},
            }
            opt = opt[size..];
        }
    }

    fn expire(self: *Config, now: u64) void {
        const info = &self.info;
        if (info.valid_until != 0 and now >= info.valid_until) {
            info.global_state = .absent;
            info.global = .any;
            info.valid_until = 0;
            info.preferred_until = 0;
            self.global_deadline = null;
        } else if (info.global_state == .preferred and now >= info.preferred_until) info.global_state = .deprecated;
        if (info.router_until != 0 and now >= info.router_until) {
            info.router = .any;
            info.router_until = 0;
            self.router_attempts = 0;
            self.next_router = now;
        }
        if (info.prefix_until != 0 and now >= info.prefix_until) {
            info.prefix = .any;
            info.prefix_len = 0;
            info.prefix_until = 0;
        }
        if (info.dns_until != 0 and now >= info.dns_until) {
            info.dns = .any;
            info.dns_until = 0;
        }
    }

    /// The caller drains pending actions into a single reusable TX frame.
    pub fn tick(self: *Config, now: u64) ?Action {
        self.expire(now);
        const info = &self.info;
        if (info.link_state == .tentative) {
            if (self.link_deadline) |until| {
                if (now < until) return null;
                info.link_state = .preferred;
                if (info.router.isAny()) self.next_router = now;
            } else {
                self.link_deadline = now +| self.cache.retransmit;
                return .{ .detect = info.link };
            }
        }
        if (info.link_state != .preferred) return null;
        if (info.global_state == .tentative) {
            if (self.global_deadline) |until| {
                if (now >= until)
                    info.global_state = if (now < info.preferred_until) .preferred else .deprecated;
            } else {
                self.global_deadline = now +| self.cache.retransmit;
                return .{ .detect = info.global };
            }
        }
        if (self.next_router) |deadline| {
            if (now >= deadline) {
                self.router_attempts += 1;
                self.next_router = if (self.router_attempts == 3) null else now +| 4 * second;
                return .solicit_router;
            }
        }
        if (self.cache.tick(now)) |request| return .{ .resolve = request };
        return null;
    }

    /// Prefer the destination itself for local delivery, then a source
    /// matching the scope of the route. Never leak ::1 onto the link.
    pub fn source(self: *const Config, bound: Address, dest: Address, index: u32) !Address {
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
    pub fn nextHop(self: *const Config, dest: Address) !Address {
        if (dest.isLinkLocal() or dest.isMulticast() or
            (self.info.prefix_len != 0 and dest.matches(self.info.prefix, self.info.prefix_len))) return dest;
        if (self.info.router.isAny()) return error.NetworkUnreachable;
        return self.info.router;
    }
};

const guest_mac: Mac = .{ 0x52, 0x54, 0, 0xca, 0x7e, 0x15 };
const router = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 1 });
const prefix64 = Address.fromWords(.{ 0x2001, 0xdb8, 1, 2, 0, 0, 0, 0 });

fn offer(valid: u32, preferred: u32) [88]u8 {
    var body: [88]u8 = @splat(0);
    body[0] = 134;
    body[4] = 63;
    body[7] = 60;
    body[16..24].* = .{ 1, 1, 2, 3, 4, 5, 6, 7 };
    body[24..32].* = .{ 5, 1, 0, 0, 0, 0, 5, 0 };
    body[32..36].* = .{ 3, 4, 64, 0xc0 };
    mem.writeInt(u32, body[36..40], valid, .big);
    mem.writeInt(u32, body[40..44], preferred, .big);
    body[48..64].* = prefix64.bytes;
    body[64..72].* = .{ 25, 3, 0, 0, 0, 0, 0, 30 };
    body[72..88].* = router.bytes;
    return body;
}

test "DAD, solicited-node addresses and independent prefix and router lifetimes" {
    const t = std.testing;
    var config = Config{};
    try t.expect(config.owns(.loopback));
    config.start(guest_mac, 0);
    const link = config.tick(0).?.detect;
    try t.expect(link.eql(.fromWords(.{ 0xfe80, 0, 0, 0, 0x5054, 0xff, 0xfeca, 0x7e15 })));
    try t.expect(!config.owns(link) and config.solicited(link.solicitedNode()));
    try t.expect(config.tick(second - 1) == null);
    try t.expect(config.tick(second).? == .solicit_router and config.owns(link));
    const valid = offer(120, 10);
    try config.advertise(router, &valid, second);
    try t.expectEqual(1280, config.info.mtu);
    try t.expectEqual(63, config.info.hops);
    try t.expect(config.info.dns.eql(router));
    const global = config.tick(second).?.detect;
    try t.expect(!config.owns(global));
    try t.expect(config.tick(2 * second) == null and config.owns(global));
    const remote = Address.fromWords(.{ 0x2001, 0xdb8, 1, 3, 0, 0, 0, 7 });
    try t.expect((try config.nextHop(remote)).eql(router));
    try t.expect((try config.nextHop(prefix64)).eql(prefix64));
    try t.expect((try config.source(.any, remote, 0)).eql(global));
    try t.expect((try config.source(.any, router, 0)).eql(link));
    try t.expectError(error.AddressNotAvailable, config.source(.loopback, router, 1));
    try t.expect(config.tick(12 * second) == null);
    try t.expectEqual(.deprecated, config.info.global_state);
    try t.expect(config.tick(32 * second) == null and config.info.dns.isAny());
    try t.expect(config.tick(62 * second).? == .solicit_router);
    try t.expectError(error.NetworkUnreachable, config.nextHop(remote));
    try t.expect(config.owns(global));
    _ = config.tick(122 * second);
    try t.expect(!config.owns(global) and config.info.prefix_len == 0);
}

test "invalid advertisements cannot partially configure a link and short lifetimes are guarded" {
    const t = std.testing;
    var config = Config{};
    config.start(guest_mac, 0);
    _ = config.tick(0);
    _ = config.tick(second);
    var malformed = offer(18000, 15000);
    malformed[65] = 0;
    try t.expectError(error.InvalidOption, config.advertise(router, &malformed, second));
    try t.expect(config.info.router.isAny() and config.info.hops == 64);
    try t.expectError(error.InvalidRouter, config.advertise(prefix64, &offer(120, 1), second));
    try config.advertise(router, &offer(18000, 15000), second);
    _ = config.tick(second);
    _ = config.tick(2 * second);
    try config.advertise(router, &offer(0, 0), 3 * second);
    try t.expectEqual(7203 * second, config.info.valid_until);
    try t.expectEqual(.deprecated, config.info.global_state);
    try t.expectEqual(0, config.info.prefix_len);
    try config.advertise(router, &offer(1, 1), 4 * second);
    try t.expectEqual(7203 * second, config.info.valid_until);
    try config.advertise(router, &offer(18000, 10000), 5 * second);
    try t.expectEqual(.preferred, config.info.global_state);
    try t.expectEqual(18005 * second, config.info.valid_until);
}

test "duplicate link-local address blocks discovery while loopback stays usable" {
    const t = std.testing;
    var config = Config{};
    config.start(guest_mac, 0);
    const address = config.tick(0).?.detect;
    try t.expect(config.conflict(address));
    try t.expect(!config.conflict(address));
    try t.expect(config.tick(4 * second) == null);
    try t.expect(!config.owns(address) and config.owns(.loopback));
    try t.expectEqual(.duplicate, config.info.link_state);
    try t.expectEqual(1, config.info.duplicates);
}
