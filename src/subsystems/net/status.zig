//! Layer 3 immutable link inventory. The network mutex protects sampling.
//! Readers derive routes and address records from the same copied leases
//! without holding a lock or retaining a live driver or transport pointer.

const std = @import("std");
const native = @import("../../abi/native.zig");
const links = @import("../../abi/net_link.zig");
const Address = @import("../../abi/ipv6.zig").Address;

/// An assigned or tentative IPv6 address with Linux scope and state bits.
pub const Address6 = struct {
    ip: Address,
    prefix: u8,
    scope: u8,
    flags: u8,
};

/// Connected prefix or default gateway, in numeric host order.
pub const Route4 = struct {
    destination: u32 = 0,
    gateway: u32 = 0,
    bits: u8 = 0,

    /// Expand a prefix without shifting by the width of a word.
    pub fn mask(self: Route4) u32 {
        return if (self.bits == 0) 0 else @as(u32, 0xffffffff) << @intCast(32 - self.bits);
    }
};

/// Link-local, advertised on-link or default IPv6 route.
pub const Route6 = struct {
    destination: Address = .any,
    gateway: Address = .any,
    bits: u8 = 0,
};

/// One independent link, including traffic that has crossed the driver.
pub const Row = struct {
    info: native.LinkInfo = .{},
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
    multicast: u64 = 0,
    arp_ip: u32 = 0,
    arp_mac: [6]u8 = @splat(0),

    /// Canonical label for a present device.
    pub fn name(self: *const Row) []const u8 {
        return links.name(self.info.index).?;
    }

    /// Reflect the stable tie breaker for equal-length routes.
    pub fn metric(self: *const Row) u32 {
        return @intCast(links.slotForIndex(self.info.index) orelse 0);
    }

    /// Enumerate loopback or link-local first and the SLAAC address second.
    pub fn address6(self: *const Row, position: usize) ?Address6 {
        if (position >= 2) return null;
        if (self.info.index == links.loopback)
            return if (position == 0) .{ .ip = .loopback, .prefix = 128, .scope = 0x10, .flags = 0x80 } else null;
        const v6 = &self.info.ipv6;
        const link = position == 0;
        const state = if (link) v6.link_state else v6.global_state;
        const flags: u8 = switch (state) {
            .absent => return null,
            .preferred => 0,
            .tentative => 0x40,
            .deprecated => 0x20,
            .duplicate => 0x48,
        };
        return .{
            .ip = if (link) v6.link else v6.global,
            .prefix = 64,
            .scope = if (link) 0x20 else 0,
            .flags = if (link) flags | 0x80 else flags,
        };
    }

    /// Route slots are independent. A missing prefix need not imply a
    /// missing default route.
    pub fn route4(self: *const Row, position: usize) ?Route4 {
        const ip = &self.info.config.info;
        if (self.info.flags & 1 == 0 or ip.address == 0) return null;
        if (position == 0 and ip.prefix_len != 0) {
            var route = Route4{ .bits = ip.prefix_len };
            route.destination = ip.address & route.mask();
            return route;
        }
        return if (position == 1 and ip.gateway != 0) .{ .gateway = ip.gateway } else null;
    }

    /// Hide learned routes until source selection can use them. Mask
    /// non-prefix bits even if the advertising router left them set.
    pub fn route6(self: *const Row, position: usize) ?Route6 {
        if (self.info.flags & 1 == 0) return null;
        if (self.info.index == links.loopback)
            return if (position == 0) .{ .destination = .loopback, .bits = 128 } else null;
        const ip = &self.info.ipv6;
        if (ip.link_state != .preferred) return null;
        if (position == 0)
            return .{ .destination = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 0 }), .bits = 64 };
        if (ip.global_state != .preferred and ip.global_state != .deprecated) return null;
        if (position == 1 and ip.prefix_len != 0) {
            const prefix = std.mem.readInt(u128, &ip.prefix.bytes, .big);
            const mask = @as(u128, std.math.maxInt(u128)) << @as(u7, @intCast(128 - ip.prefix_len));
            var route = Route6{ .bits = ip.prefix_len };
            std.mem.writeInt(u128, &route.destination.bytes, prefix & mask, .big);
            return route;
        }
        return if (position == 2 and !ip.router.isAny()) .{ .gateway = ip.router } else null;
    }
};

/// Bounded storage for loopback and all boot-time Ethernet devices.
pub const Snapshot = struct {
    rows: [links.capacity + 1]Row = undefined,
    count: usize = 0,

    /// Only initialized rows are visible to a reader.
    pub fn items(self: *const Snapshot) []const Row {
        return self.rows[0..self.count];
    }
};

/// One optional copy of every neighbor cache for a route netlink dump.
/// Stored separately so ordinary procfs reads need only the link rows.
pub const Neighbors = struct {
    entries: [links.capacity][native.neighbor_capacity]native.Neighbor6 = undefined,
    counts: [links.capacity]usize = @splat(0),

    /// Return only copied entries for an Ethernet index.
    pub fn items(self: *const Neighbors, index: u32) []const native.Neighbor6 {
        const slot = links.slotForIndex(index) orelse return &.{};
        return self.entries[slot][0..self.counts[slot]];
    }
};

/// The network layer captures these values together for a read-only query.
pub const Tables = struct {
    snapshot: Snapshot = .{},
    neighbors: Neighbors = .{},
    now: u64 = 0,
};
