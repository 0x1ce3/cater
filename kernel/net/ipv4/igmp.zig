//! Layer 3 IGMPv2 host membership reports for the Ethernet link.
//! The interface mutex serializes updates with UDP joins and packet input.
//! One timer record represents every local subscriber to the same group.

const std = @import("std");
const native = @import("cater_abi").native;
const groups = @import("../ip_group.zig");
const udp = @import("../udp/mod.zig");

/// The wire message is eight bytes including its checksum.
pub const Message = struct {
    kind: u8,
    address: u32,
};

const Timers = @import("../group_timers.zig").Timers(u32, native.membership_capacity * native.udp_capacity, groups.all_hosts);

/// Tracks active groups independently of the individual socket lifetimes.
pub const Host = struct {
    timers: Timers = .{},
    v1_until: u64 = 0,

    /// New leases invalidate old report deadlines and router state.
    pub fn reset(self: *Host, address: u32, now: u64) void {
        self.timers.count = 0;
        self.v1_until = 0;
        self.timers.random = .init(now ^ address);
    }

    /// Reconcile final closes, joins and leaves. Emit one packet per pass.
    pub fn tick(self: *Host, table: *const udp.Table, index: u32, now: u64) ?Message {
        self.timers.collect(table, index, now);
        const event = self.timers.next(now, now >= self.v1_until) orelse return null;
        return .{
            .address = event.address,
            .kind = if (event.leave) 0x17 else if (now < self.v1_until) 0x12 else 0x16,
        };
    }

    /// Honor valid queries and suppress pending reports on hearing a peer.
    /// The caller verifies the IP destination, TTL and both checksums.
    pub fn receive(self: *Host, dest: u32, kind: u8, response: u8, address: u32, now: u64) bool {
        if (kind == 0x11) {
            if (address == 0) {
                if (dest != groups.all_hosts) return false;
                if (response == 0) self.v1_until = now +| 400_000_000;
            } else if (!groups.multicast(address) or dest != address or response == 0) return false;
            const interval: u64 = if (response == 0) 10_000_000 else @as(u64, response) * 100_000;
            self.timers.query(if (address == 0) null else address, now, interval);
            return true;
        }
        if ((kind == 0x12 or kind == 0x16) and address == dest) self.timers.suppress(address);
        return false;
    }
};

test "one Ethernet report per group, query suppression and last leave" {
    const t = std.testing;
    const group: u32 = 0xef010203;
    var host = Host{};
    var a = udp.Endpoint{ .local = .{ .ip = 0, .port = 17 } };
    var b = udp.Endpoint{ .local = .{ .ip = 0, .port = 18 } };
    var table = udp.Table{};
    table.slots[0] = &a;
    table.slots[1] = &b;
    try a.memberships.join(groups.all_hosts, 1);
    try a.memberships.join(group, 2);
    try t.expect(host.tick(&table, 1, 100) == null);
    try a.memberships.join(group, 1);
    try b.memberships.join(group, 1);
    try t.expectEqual(Message{ .kind = 0x16, .address = group }, host.tick(&table, 1, 200).?);
    try t.expectEqual(1, host.timers.count);
    try t.expect(!host.receive(group, 0x16, 0, group, 300));
    try t.expect(host.tick(&table, 1, 20_000_000) == null);
    try t.expect(!host.receive(group, 0x11, 10, 0, 20_000_001));
    try t.expect(host.receive(group, 0x11, 10, group, 20_000_002));
    try t.expectEqual(0x16, host.tick(&table, 1, 21_000_002).?.kind);
    a.release();
    try t.expect(host.tick(&table, 1, 22_000_000) == null);
    try b.memberships.leave(group, 1);
    try t.expectEqual(Message{ .kind = 0x17, .address = group }, host.tick(&table, 1, 23_000_000).?);
    try t.expectEqual(0, host.timers.count);
}

test "older queriers select v1 reports without leave messages" {
    const t = std.testing;
    var host = Host{};
    var endpoint = udp.Endpoint{ .local = .{ .ip = 0, .port = 0 } };
    var table = udp.Table{};
    table.slots[0] = &endpoint;
    try endpoint.memberships.join(0xef020304, 1);
    try t.expect(host.receive(groups.all_hosts, 0x11, 0, 0, 100));
    try t.expectEqual(0x12, host.tick(&table, 1, 200).?.kind);
    try t.expectEqual(0x12, host.tick(&table, 1, 10_000_201).?.kind);
    endpoint.release();
    try t.expect(host.tick(&table, 1, 11_000_000) == null);
    try t.expectEqual(0, host.timers.count);
}
