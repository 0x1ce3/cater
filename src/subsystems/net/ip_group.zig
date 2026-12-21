//! Layer 3 IPv4 multicast and broadcast policy. The interface mutex guards
//! socket settings and membership lists. Wire addresses use host-order u32s
//! here and convert to network order only at the ABI and packet boundaries.

const std = @import("std");
const native = @import("../../abi/native.zig");
const posix = @import("../../abi/posix.zig");
const ip = @import("ip_address.zig");

/// Every multicast-capable interface listens to all hosts.
pub const all_hosts: u32 = 0xe0000001;
/// IGMPv2 leave notifications go to all routers on the link.
pub const all_routers: u32 = 0xe0000002;

/// Recognize assignable multicast destinations, excluding the reserved base.
pub fn multicast(address: u32) bool {
    return address >= all_hosts and address < 0xf0000000;
}

/// Recognize the limited broadcast and this link's directed broadcast.
pub fn broadcast(target: u32, address: u32, mask: u32) bool {
    return target == 0xffffffff or (address != 0 and mask != 0 and ~mask >= 3 and target == address | ~mask);
}

/// Map the low 23 bits as specified by RFC 1112 section 6.4.
pub fn mac(address: u32) [6]u8 {
    return .{ 1, 0, 0x5e, @truncate((address >> 16) & 0x7f), @truncate(address >> 8), @truncate(address) };
}

/// A request may name an interface by local address, index, both or neither.
pub const Interface = struct {
    address: u32 = 0,
    index: i32 = 0,

    /// Resolve an unspecified address or index, rejecting inconsistent pairs.
    pub fn select(self: Interface, index: u32, primary: u32, bound: u32) !Interface {
        if (self.index != 0 and self.index != index and self.index != native.loopback_index) return error.NoDevice;
        if (self.address != 0 and !ip.local(self.address, primary)) return error.AddressNotAvailable;
        const hint = if (self.address != 0) self.address else if (ip.local(bound, primary)) bound else 0;
        const local = if (self.index != 0) self.index == native.loopback_index else ip.loopback(hint) or primary == 0;
        const address = if (hint != 0) hint else if (local) native.loopback_address else primary;
        if (address == 0 or ip.loopback(address) != local) return error.NoDevice;
        if (ip.local(bound, primary) and bound != address) return error.AddressNotAvailable;
        return .{ .address = address, .index = if (local) native.loopback_index else @intCast(index) };
    }
};

/// Settings follow the open file across descriptor aliases and fork.
pub const Settings = struct {
    device: u32 = 0,
    broadcast_allowed: bool = false,
    reuse: bool = false,
    all: bool = true,
    loop: bool = true,
    ttl: u8 = 1,
    output: Interface = .{},

    /// Return a scalar option only when it applies to an IPv4 datagram.
    pub fn get(self: Settings, level: u64, name: u64) ?i32 {
        if (level == posix.SOL_SOCKET) return switch (name) {
            posix.SO_BROADCAST => @intFromBool(self.broadcast_allowed),
            posix.SO_REUSEADDR => @intFromBool(self.reuse),
            else => null,
        };
        if (level != posix.IPPROTO_IP) return null;
        return switch (name) {
            posix.IP_MULTICAST_ALL => @intFromBool(self.all),
            posix.IP_MULTICAST_LOOP => @intFromBool(self.loop),
            posix.IP_MULTICAST_TTL => self.ttl,
            else => null,
        };
    }

    /// The caller has already selected one of the scalar options above.
    pub fn set(self: *Settings, level: u64, name: u64, value: i32) !void {
        if (level == posix.SOL_SOCKET) {
            switch (name) {
                posix.SO_BROADCAST => self.broadcast_allowed = value != 0,
                posix.SO_REUSEADDR => self.reuse = value != 0,
                else => return error.InvalidArgument,
            }
        } else switch (name) {
            posix.IP_MULTICAST_ALL => self.all = (std.math.cast(u1, value) orelse return error.InvalidArgument) == 1,
            posix.IP_MULTICAST_LOOP => self.loop = value != 0,
            posix.IP_MULTICAST_TTL => self.ttl = if (value == -1) 1 else std.math.cast(u8, value) orelse return error.InvalidArgument,
            else => return error.InvalidArgument,
        }
    }
};

/// A compact list of distinct group and interface pairs owned by one socket.
pub const Memberships = struct {
    list: [native.membership_capacity]native.IpMembership = @splat(.{}),
    count: usize = 0,

    /// Return only live memberships for lookup and protocol reporting.
    pub fn items(self: *const Memberships) []const native.IpMembership {
        return self.list[0..self.count];
    }

    /// Return the position of one exact membership.
    pub fn find(self: *const Memberships, address: u32, index: i32) ?usize {
        for (self.items(), 0..) |item, i| {
            if (item.address == address and item.ifindex == index) return i;
        }
        return null;
    }

    /// Joining twice is an error and leaves the previous membership intact.
    pub fn join(self: *Memberships, address: u32, index: i32) !void {
        if (!multicast(address)) return error.InvalidArgument;
        if (self.find(address, index) != null) return error.AddressInUse;
        if (self.count == self.list.len) return error.NoBufferSpace;
        self.list[self.count] = .{ .address = address, .ifindex = index };
        self.count += 1;
    }

    /// Remove the exact pair and clear the unused diagnostic slot.
    pub fn leave(self: *Memberships, address: u32, index: i32) !void {
        if (!multicast(address)) return error.InvalidArgument;
        const at = self.find(address, index) orelse return error.AddressNotAvailable;
        self.count -= 1;
        self.list[at] = self.list[self.count];
        self.list[self.count] = .{};
    }
};

test "broadcast boundaries and multicast alias mapping" {
    const t = std.testing;
    try t.expect(broadcast(0xffffffff, 0, 0));
    try t.expect(broadcast(0x0a2affff, 0x0a2a012a, 0xffff0000));
    try t.expect(!broadcast(0x0a2a01ff, 0x0a2a012a, 0xffff0000));
    try t.expect(!broadcast(0x0a2a0000, 0x0a2a012a, 0xffff0000));
    try t.expect(!multicast(0xe0000000) and multicast(0xefffffff) and !multicast(0xf0000000));
    try t.expectEqual([6]u8{ 1, 0, 94, 0, 0, 1 }, mac(all_hosts));
    try t.expectEqual(mac(all_hosts), mac(0xef800001));
}

test "bounded memberships preserve other interfaces and reclaim capacity" {
    const t = std.testing;
    var groups: Memberships = .{};
    try t.expectError(error.InvalidArgument, groups.join(1, 1));
    try groups.join(all_hosts, 1);
    try groups.join(all_hosts, 2);
    try t.expectError(error.AddressInUse, groups.join(all_hosts, 2));
    for (2..native.membership_capacity) |i| try groups.join(all_hosts + @as(u32, @intCast(i)), 1);
    try t.expectError(error.NoBufferSpace, groups.join(0xef000003, 1));
    try groups.leave(all_hosts, 1);
    try t.expect(groups.find(all_hosts, 2) != null);
    try t.expectError(error.AddressNotAvailable, groups.leave(all_hosts, 1));
    try groups.join(0xef000003, 1);
}

/// Matching multicast or broadcast transmissions use link-layer addressing
/// directly. A local copy keeps the original destination for IP_PKTINFO.
pub const Route = struct {
    source: Interface,
    group: bool,
    loop: bool,
    ttl: u8,

    /// TTL zero and the loopback device never emit a physical frame.
    pub fn external(self: Route) bool {
        return self.source.index != native.loopback_index and self.ttl != 0;
    }
};

/// Resolve a UDP group route, returning null for ordinary unicast.
pub fn route(index: u32, primary: u32, mask: u32, settings: Settings, bound: u32, target: u32, request: Interface, ttl: u8) !?Route {
    const group = multicast(target);
    if (!group and !broadcast(target, primary, mask)) return null;
    if (!group and !settings.broadcast_allowed) return error.PermissionDenied;
    if (!group and primary == 0) return error.WouldBlock;
    const origin = if (multicast(bound) or broadcast(bound, primary, mask)) 0 else bound;
    if (origin != 0 and !ip.local(origin, primary)) return error.AddressNotAvailable;
    const chosen = if (group and request.address == 0 and request.index == 0) settings.output else request;
    var output = chosen;
    if (settings.device != 0) {
        if (output.index != 0 and output.index != settings.device) return error.InvalidArgument;
        output.index = @intCast(settings.device);
    }
    const source = try output.select(index, primary, origin);
    if (!group and source.index != index) return error.AddressNotAvailable;
    return .{ .source = source, .group = group, .loop = !group or settings.loop, .ttl = if (group) settings.ttl else ttl };
}

test "group routing honors permission, loopback selection and TTL zero" {
    const t = std.testing;
    const address: u32 = 0x0a00020f;
    const mask: u32 = 0xffffff00;
    try t.expectError(error.PermissionDenied, route(1, address, mask, .{}, 0, 0x0a0002ff, .{}, 20));
    const directed = (try route(1, address, mask, .{ .broadcast_allowed = true }, 0, 0x0a0002ff, .{}, 20)).?;
    try t.expect(directed.external() and directed.loop and !directed.group);
    try t.expectEqual(20, directed.ttl);
    try t.expect((try route(1, address, mask, .{}, 0, address, .{}, 0)) == null);
    const zero = (try route(1, address, mask, .{ .ttl = 0 }, 0, all_hosts, .{}, 20)).?;
    try t.expect(!zero.external() and zero.loop);
    try t.expectEqual(address, zero.source.address);
    const local = (try route(1, address, mask, .{}, 0, all_hosts, .{ .index = native.loopback_index }, 1)).?;
    try t.expectEqual(native.loopback_address, local.source.address);
    try t.expect(!local.external());
    try t.expectError(error.NoDevice, route(1, address, mask, .{}, 0, all_hosts, .{ .index = 2, .address = address }, 1));
}
