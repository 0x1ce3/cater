//! Layer 3 multicast listener timers shared by IGMP and MLD. Callers
//! hold the interface mutex. No state references an individual socket,
//! so final close and address expiry can be reconciled on the next tick.
const std = @import("std");
const native = @import("../../abi/native.zig");

/// Bounded host listener state. Each family specifies its implicit group
/// and reserves enough slots for all subscriptions plus discovery groups.
pub fn Timers(comptime Address: type, comptime capacity: usize, comptime implicit: Address) type {
    return struct {
        const Self = @This();
        const Record = struct {
            address: Address,
            subscribed: bool = true,
            last_reporter: bool = false,
            repeat: bool = true,
            due: ?u64,
        };
        /// One packet can be emitted per service pass.
        pub const Event = struct { address: Address, leave: bool };

        records: [capacity]Record = undefined,
        count: usize = 0,
        random: std.Random.DefaultPrng = .init(0),

        fn delay(self: *Self, now: u64, interval: u64) u64 {
            if (interval == 0) return now;
            return now +| (1 + self.random.random().uintLessThan(u64, interval));
        }

        /// Include a kernel or socket listener, deduplicating interface joins.
        pub fn subscribe(self: *Self, address: Address, now: u64) void {
            if (std.meta.eql(address, implicit)) return;
            for (self.records[0..self.count]) |*record| {
                if (std.meta.eql(record.address, address)) {
                    record.subscribed = true;
                    return;
                }
            }
            // Leaves can temporarily fill the list after a burst of closes.
            // Another pass retries new subscriptions once those retire.
            if (self.count == self.records.len) return;
            self.records[self.count] = .{ .address = address, .due = now };
            self.count += 1;
        }

        /// Refresh membership from live sockets on this Ethernet interface.
        pub fn collect(self: *Self, table: anytype, now: u64) void {
            for (self.records[0..self.count]) |*record| record.subscribed = false;
            for (table.slots) |entry| {
                const endpoint = entry orelse continue;
                if (endpoint.dropped.load(.acquire)) continue;
                for (endpoint.memberships.items()) |member| {
                    if (member.ifindex == native.ethernet_index) self.subscribe(member.address, now);
                }
            }
        }

        /// Retire missing listeners and schedule a second unsolicited report.
        pub fn next(self: *Self, now: u64, send_leaves: bool) ?Event {
            var i: usize = 0;
            while (i < self.count) {
                const record = &self.records[i];
                if (!record.subscribed) {
                    const leave = record.last_reporter and send_leaves;
                    const address = record.address;
                    self.count -= 1;
                    record.* = self.records[self.count];
                    if (leave) return .{ .address = address, .leave = true };
                    continue;
                }
                i += 1;
                const due = record.due orelse continue;
                if (now < due) continue;
                record.due = if (record.repeat) self.delay(now, 10_000_000) else null;
                record.repeat = false;
                record.last_reporter = true;
                return .{ .address = record.address, .leave = false };
            }
            return null;
        }

        /// A later query may shorten a delay but never postpones a response.
        pub fn query(self: *Self, group: ?Address, now: u64, interval: u64) void {
            for (self.records[0..self.count]) |*record| {
                if (group) |address| if (!std.meta.eql(record.address, address)) continue;
                if (record.due == null or record.due.? > now +| interval)
                    record.due = self.delay(now, interval);
            }
        }

        /// A peer answered for the group. We are no longer the last reporter.
        pub fn suppress(self: *Self, address: Address) void {
            for (self.records[0..self.count]) |*record| {
                if (!std.meta.eql(record.address, address)) continue;
                record.due = null;
                record.last_reporter = false;
                record.repeat = false;
            }
        }
    };
}
