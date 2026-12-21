//! Layer 3 MLDv1 host listener. The interface mutex serializes socket
//! subscriptions, discovery groups and ICMPv6 input. Timers never allocate.
const std = @import("std");
const native = @import("../../abi/native.zig");
const device = @import("../../drivers/net/device.zig");
const Address = @import("../../abi/ipv6.zig").Address;
const Config = @import("autoconf.zig").Config;
const neighbor = @import("neighbor.zig");
const udp = @import("udp6.zig");
const wire = @import("ipv6_wire.zig");
const capacity = native.udp6_capacity * native.membership_capacity + 2;
const Timers = @import("group_timers.zig").Timers(Address, capacity, .all_nodes);
const report = 131;
const done = 132;
const query = 130;

/// Listener state for one Ethernet interface. The all-nodes group is
/// implicit and must never be reported to a multicast router.
pub const Host = struct {
    timers: Timers = .{},
    seeded: bool = false,

    /// Emit one report or Done with a Hop-by-Hop Router Alert (RFC 2710).
    pub fn tick(self: *Host, config: *Config, ports: *const udp.Table, now: u64, out: *device.Frame) usize {
        const info = &config.info;
        if (info.link_state == .absent or info.link_state == .duplicate) return 0;
        if (!self.seeded) {
            self.timers.random = .init(now ^ std.mem.readInt(u32, config.mac[2..6], .big));
            self.seeded = true;
        }
        self.timers.collect(ports, config.index, now);
        self.timers.subscribe(info.link.solicitedNode(), now);
        if (info.global_state != .absent and info.global_state != .duplicate)
            self.timers.subscribe(info.global.solicitedNode(), now);
        const event = self.timers.next(now, true) orelse return 0;
        // Before DAD completes an unspecified source permits a snooping
        // switch to learn the solicited-node group (RFC 3590).
        const src = if (info.link_state == .preferred) info.link else Address.any;
        const dst = if (event.leave) Address.all_routers else event.address;
        const offset = wire.start + 8;
        out[wire.start..offset].* = .{ 58, 0, 5, 2, 0, 0, 1, 0 };
        const body = out[offset..][0..24];
        @memset(body[0..8], 0);
        body[0] = if (event.leave) done else report;
        body[8..24].* = event.address.bytes;
        wire.put16(body[2..], wire.checksum(src, dst, 58, body));
        if (event.leave) info.mld_done +%= 1 else info.mld_reports +%= 1;
        return wire.header(out, config.mac, neighbor.multicastMac(dst), src, dst, 0, 1, 0, 32);
    }

    /// Check link scope and router alert before touching a pending timer.
    /// The caller verifies the ICMPv6 checksum and code.
    pub fn receive(self: *Host, packet: wire.Packet, now: u64) bool {
        const body = packet.body;
        if (!packet.src.isLinkLocal() or packet.hops != 1 or !packet.alert or body.len != 24) return false;
        const group = Address{ .bytes = body[8..24].* };
        if (group.isAny()) {
            if (body[0] != query or !packet.dst.eql(.all_nodes)) return false;
        } else if (!group.isMulticast() or !packet.dst.eql(group)) return false;
        switch (body[0]) {
            query => self.timers.query(if (group.isAny()) null else group, now, @as(u64, wire.get16(body[4..])) * 1000),
            report => self.timers.suppress(group),
            else => return false,
        }
        return true;
    }
};

test "MLD announces tentative groups and only sends Done for a last reporter" {
    const t = std.testing;
    var host = Host{};
    var config = Config{};
    var table = udp.Table{};
    var out: device.Frame = undefined;
    config.start(.{ 2, 4, 0, 0, 0, 1 }, 0);
    const n = host.tick(&config, &table, 0, &out);
    var packet = wire.Packet.parse(out[14..n]).?;
    try t.expect(packet.alert and packet.src.isAny() and packet.dst.eql(config.info.link.solicitedNode()));
    try t.expectEqual(0, wire.checksum(packet.src, packet.dst, 58, packet.body));
    config.info.link_state = .preferred;
    try t.expect(host.tick(&config, &table, 11_000_000, &out) > 0);
    const group = Address.fromWords(.{ 0xff02, 0, 0, 0, 0, 0, 0, 55 });
    var a = udp.Endpoint{ .local = .{} };
    var b = udp.Endpoint{ .local = .{} };
    table.slots[0] = &a;
    table.slots[1] = &b;
    try a.memberships.join(group, 2);
    try b.memberships.join(.all_nodes, 1);
    try t.expectEqual(0, host.tick(&config, &table, 12_000_000, &out));
    try a.memberships.join(group, 1);
    try b.memberships.join(group, 1);
    const first = host.tick(&config, &table, 13_000_000, &out);
    packet = wire.Packet.parse(out[14..first]).?;
    try t.expectEqual(report, packet.body[0]);
    try t.expect(packet.dst.eql(group) and packet.src.isLinkLocal());
    packet.hops = 2;
    try t.expect(!host.receive(packet, 13_000_001));
    packet.hops = 1;
    packet.alert = false;
    try t.expect(!host.receive(packet, 13_000_001));
    packet.alert = true;
    try t.expect(host.receive(packet, 13_000_001));
    try t.expectEqual(0, host.tick(&config, &table, 24_000_000, &out));
    a.release();
    var request: [24]u8 = @splat(0);
    request[0] = query;
    request[8..24].* = group.bytes;
    packet.body = &request;
    try t.expect(host.receive(packet, 25_000_000));
    try t.expect(host.tick(&config, &table, 25_000_000, &out) != 0);
    b.release();
    const last = host.tick(&config, &table, 26_000_000, &out);
    packet = wire.Packet.parse(out[14..last]).?;
    try t.expectEqual(done, packet.body[0]);
    try t.expect(packet.dst.eql(.all_routers));
    try t.expectEqualSlices(u8, &group.bytes, packet.body[8..]);
    try t.expectEqual(1, config.info.mld_done);
    try t.expectEqual(4, config.info.mld_reports);
}
