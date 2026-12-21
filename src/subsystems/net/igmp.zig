//! Layer 3 IGMPv2 host membership reports for the Ethernet link.
//! The interface mutex serializes updates with UDP joins and packet input.
//! One timer record represents every local subscriber to the same group.

const std = @import("std");
const native = @import("../../abi/native.zig");
const groups = @import("ip_group.zig");
const udp = @import("udp.zig");

/// The wire message is eight bytes including its checksum.
pub const Message = struct {
    kind: u8,
    address: u32,
};

const Record = struct {
    address: u32,
    subscribed: bool = true,
    last_reporter: bool = false,
    repeat: bool = true,
    due: ?u64,
};

/// Tracks active groups independently of the individual socket lifetimes.
pub const Host = struct {
    records: [native.membership_capacity * native.udp_capacity]Record = undefined,
    count: usize = 0,
    v1_until: u64 = 0,
    random: std.Random.DefaultPrng = .init(0),

    /// New leases invalidate old report deadlines and router state.
    pub fn reset(self: *Host, address: u32, now: u64) void {
        self.count = 0;
        self.v1_until = 0;
        self.random = .init(now ^ address);
    }

    fn delay(self: *Host, now: u64, interval: u64) u64 {
        return now +| (1 + self.random.random().uintLessThan(u64, interval));
    }

    fn subscribe(self: *Host, address: u32, now: u64) void {
        if (address == groups.all_hosts) return;
        for (self.records[0..self.count]) |*record| {
            if (record.address == address) {
                record.subscribed = true;
                return;
            }
        }
        // A burst of releases and replacements can fill the list until
        // pending leaves retire. A later timer pass retries new groups.
        if (self.count == self.records.len) return;
        self.records[self.count] = .{ .address = address, .due = now };
        self.count += 1;
    }

    /// Reconcile final closes, joins and leaves. Emit one packet per pass.
    pub fn tick(self: *Host, table: *const udp.Table, now: u64) ?Message {
        for (self.records[0..self.count]) |*record| record.subscribed = false;
        for (table.slots) |entry| {
            const endpoint = entry orelse continue;
            if (endpoint.dropped.load(.acquire)) continue;
            for (endpoint.memberships.items()) |member| {
                if (member.ifindex == native.ethernet_index) self.subscribe(member.address, now);
            }
        }
        var i: usize = 0;
        while (i < self.count) {
            const record = &self.records[i];
            if (!record.subscribed) {
                const leave = record.last_reporter and now >= self.v1_until;
                const address = record.address;
                self.count -= 1;
                record.* = self.records[self.count];
                if (leave) return .{ .kind = 0x17, .address = address };
                continue;
            }
            i += 1;
            const due = record.due orelse continue;
            if (now < due) continue;
            record.due = if (record.repeat) self.delay(now, 10_000_000) else null;
            record.repeat = false;
            record.last_reporter = true;
            return .{ .kind = if (now < self.v1_until) 0x12 else 0x16, .address = record.address };
        }
        return null;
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
            for (self.records[0..self.count]) |*record| {
                if (address != 0 and record.address != address) continue;
                if (record.due == null or record.due.? > now +| interval)
                    record.due = self.delay(now, interval);
            }
            return true;
        }
        if ((kind == 0x12 or kind == 0x16) and address == dest) {
            for (self.records[0..self.count]) |*record| {
                if (record.address != address) continue;
                record.due = null;
                record.last_reporter = false;
                record.repeat = false;
            }
        }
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
    try t.expect(host.tick(&table, 100) == null);
    try a.memberships.join(group, 1);
    try b.memberships.join(group, 1);
    try t.expectEqual(Message{ .kind = 0x16, .address = group }, host.tick(&table, 200).?);
    try t.expectEqual(1, host.count);
    try t.expect(!host.receive(group, 0x16, 0, group, 300));
    try t.expect(host.tick(&table, 20_000_000) == null);
    try t.expect(!host.receive(group, 0x11, 10, 0, 20_000_001));
    try t.expect(host.receive(group, 0x11, 10, group, 20_000_002));
    try t.expectEqual(0x16, host.tick(&table, 21_000_002).?.kind);
    a.release();
    try t.expect(host.tick(&table, 22_000_000) == null);
    try b.memberships.leave(group, 1);
    try t.expectEqual(Message{ .kind = 0x17, .address = group }, host.tick(&table, 23_000_000).?);
    try t.expectEqual(0, host.count);
}

test "older queriers select v1 reports without leave messages" {
    const t = std.testing;
    var host = Host{};
    var endpoint = udp.Endpoint{ .local = .{ .ip = 0, .port = 0 } };
    var table = udp.Table{};
    table.slots[0] = &endpoint;
    try endpoint.memberships.join(0xef020304, 1);
    try t.expect(host.receive(groups.all_hosts, 0x11, 0, 0, 100));
    try t.expectEqual(0x12, host.tick(&table, 200).?.kind);
    try t.expectEqual(0x12, host.tick(&table, 10_000_201).?.kind);
    endpoint.release();
    try t.expect(host.tick(&table, 11_000_000) == null);
    try t.expectEqual(0, host.count);
}
