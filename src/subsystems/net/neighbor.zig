//! Layer 3 IPv6 neighbor cache and reachability timers for one interface.
//! Callers hold the interface mutex. No packet or endpoint pointer is
//! retained while the caller waits for address resolution.
const std = @import("std");
const native = @import("../../abi/native.zig");
const Address = @import("../../abi/ipv6.zig").Address;
const Mac = @import("../../drivers/net/device.zig").Mac;
const Entry = native.Neighbor6;
const second = 1_000_000;

/// One solicitation to emit. A null MAC requests solicited-node multicast.
pub const Request = struct { target: Address, mac: ?Mac };

/// An Ethernet source used as a next hop must be nonzero and unicast.
pub fn usable(mac: Mac) bool {
    return mac[0] & 1 == 0 and !std.mem.allEqual(u8, &mac, 0);
}

/// IPv6 multicast uses the final four IPv6 octets on Ethernet.
pub fn multicastMac(address: Address) Mac {
    return [2]u8{ 0x33, 0x33 } ++ address.bytes[12..16].*;
}

/// Bounded neighbor discovery. Resolution misses share one probe series per
/// next hop. Waiting sockets keep their payloads and look up the address again.
pub const Cache = struct {
    entries: [native.neighbor_capacity]Entry = @splat(.{}),
    last_use: [native.neighbor_capacity]u64 = @splat(0),
    retransmit: u64 = second,
    reachable: u64 = 30 * second,
    random: std.Random.DefaultPrng = .init(0),

    fn indexOf(self: *const Cache, address: Address) ?usize {
        for (self.entries, 0..) |entry, i| {
            if (entry.state != .empty and entry.address.eql(address)) return i;
        }
        return null;
    }

    fn allocate(self: *Cache, address: Address, now: u64) ?*Entry {
        var selected: ?usize = null;
        for (self.entries, 0..) |entry, i| {
            if (entry.state == .empty) {
                selected = i;
                break;
            }
            if (entry.state == .incomplete or entry.state == .probe or entry.state == .delay) continue;
            if (selected == null or self.last_use[i] < self.last_use[selected.?]) selected = i;
        }
        const i = selected orelse return null;
        self.entries[i] = .{ .address = address };
        self.last_use[i] = now;
        return &self.entries[i];
    }

    /// Resolve or schedule discovery. Stale mappings remain usable during
    /// the five-second delay and the subsequent unicast probe series.
    pub fn resolve(self: *Cache, address: Address, now: u64) !?Mac {
        if (address.isMulticast()) return multicastMac(address);
        if (!address.wireUnicast()) return error.InvalidAddress;
        if (self.indexOf(address)) |i| {
            const entry = &self.entries[i];
            self.last_use[i] = now;
            switch (entry.state) {
                .incomplete => return null,
                .failed => {
                    if (now < entry.deadline) return error.HostUnreachable;
                    entry.* = .{ .address = address, .state = .incomplete, .deadline = now };
                    return null;
                },
                .stale => {
                    entry.state = .delay;
                    entry.deadline = now +| 5 * second;
                },
                .empty => unreachable,
                else => {},
            }
            return entry.mac;
        }
        const entry = self.allocate(address, now) orelse return error.NoBufferSpace;
        entry.state = .incomplete;
        entry.deadline = now;
        return null;
    }

    /// A nonblocking sender can retry once the link is resolved or failed.
    pub fn waiting(self: *const Cache, address: Address) bool {
        const i = self.indexOf(address) orelse return false;
        return self.entries[i].state == .incomplete;
    }

    /// Learn source link-layer options in valid solicitations and router
    /// advertisements. They provide a mapping but no reachability proof.
    pub fn learn(self: *Cache, address: Address, mac: Mac, now: u64) void {
        if (!address.wireUnicast() or !usable(mac)) return;
        const entry = if (self.indexOf(address)) |i| &self.entries[i] else self.allocate(address, now) orelse return;
        if (entry.state == .empty or entry.state == .incomplete or entry.state == .failed or !std.mem.eql(u8, &entry.mac, &mac))
            entry.* = .{ .address = address, .mac = mac, .state = .stale };
    }

    /// Ignore unsolicited cache creation. The override flag controls
    /// replacement of an established mapping, including during probes.
    pub fn advertise(self: *Cache, address: Address, supplied: ?Mac, solicited: bool, override: bool, now: u64) void {
        const i = self.indexOf(address) orelse return;
        const entry = &self.entries[i];
        const pending = entry.state == .incomplete or entry.state == .failed;
        if (pending and supplied == null) return;
        if (supplied) |mac| if (!usable(mac)) return;
        const changed = supplied != null and !std.mem.eql(u8, &entry.mac, &supplied.?);
        if (!pending and changed and !override) {
            if (entry.state == .reachable) {
                entry.state = .stale;
                entry.deadline = 0;
            }
            return;
        }
        if (supplied) |mac| entry.mac = mac;
        if (solicited) {
            entry.state = .reachable;
            entry.deadline = now +| (self.reachable / 2 + self.random.random().uintLessThan(u64, self.reachable));
            entry.attempts = 0;
        } else if (changed or pending) {
            entry.state = .stale;
            entry.deadline = 0;
            entry.attempts = 0;
        }
    }

    /// Advance timers and return at most one probe per call. Failures stay
    /// visible for one second so awakened waiters can consume the result.
    pub fn tick(self: *Cache, now: u64) ?Request {
        for (&self.entries) |*entry| {
            if (now < entry.deadline) continue;
            switch (entry.state) {
                .empty, .stale => continue,
                .failed => {
                    entry.* = .{};
                    continue;
                },
                .reachable => {
                    entry.state = .stale;
                    entry.deadline = 0;
                    continue;
                },
                .delay => {
                    entry.state = .probe;
                    entry.attempts = 0;
                },
                .incomplete, .probe => {},
            }
            if (entry.attempts >= 3) {
                entry.state = .failed;
                entry.deadline = now +| second;
                entry.mac = @splat(0);
                continue;
            }
            entry.attempts += 1;
            entry.deadline = now +| self.retransmit;
            return .{ .target = entry.address, .mac = if (entry.state == .probe) entry.mac else null };
        }
        return null;
    }

    /// Snapshot all populated rows, clipping to the caller's capacity.
    pub fn snapshot(self: *const Cache, out: []Entry) usize {
        var n: usize = 0;
        for (self.entries) |entry| {
            if (entry.state == .empty) continue;
            if (n == out.len) break;
            out[n] = entry;
            n += 1;
        }
        return n;
    }
};

test "IPv6 resolution coalesces misses, verifies mappings and probes stale neighbors" {
    const t = std.testing;
    var cache = Cache{};
    const address = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 1 });
    const mac: Mac = .{ 2, 1, 2, 3, 4, 5 };
    const other: Mac = .{ 2, 1, 2, 3, 4, 6 };
    try t.expectEqual(Mac{ 0x33, 0x33, 0xff, 0, 0, 1 }, multicastMac(address.solicitedNode()));
    cache.advertise(address, mac, true, true, 1);
    try t.expect(try cache.resolve(address, 1) == null);
    try t.expect(try cache.resolve(address, 2) == null);
    try t.expect(cache.tick(2).?.mac == null);
    try t.expect(cache.tick(100) == null);
    cache.advertise(address, null, true, true, 300);
    try t.expect(cache.waiting(address));
    cache.advertise(address, mac, true, true, 301);
    try t.expectEqual(mac, (try cache.resolve(address, 302)).?);
    try t.expectEqual(.reachable, cache.entries[0].state);
    cache.advertise(address, other, true, false, 303);
    try t.expectEqual(.stale, cache.entries[0].state);
    try t.expectEqual(mac, (try cache.resolve(address, 304)).?);
    try t.expect(cache.tick(5 * second) == null);
    try t.expectEqual(mac, cache.tick(5 * second + 304).?.mac.?);
    cache.advertise(address, other, true, true, 5 * second + 305);
    try t.expectEqual(other, (try cache.resolve(address, 5 * second + 306)).?);
    try t.expect(cache.tick(60 * second) == null);
    try t.expectEqual(.stale, cache.entries[0].state);
}

test "IPv6 neighbor retries, bounded waiting, timeout and subsequent recovery" {
    const t = std.testing;
    var cache = Cache{};
    var address = Address.fromWords(.{ 0x2001, 0xdb8, 0, 0, 0, 0, 0, 1 });
    for (0..native.neighbor_capacity) |i| {
        address.bytes[15] = @intCast(i);
        try t.expect(try cache.resolve(address, 0) == null);
    }
    address.bytes[15] = 255;
    try t.expectError(error.NoBufferSpace, cache.resolve(address, 1));
    for (0..3) |attempt| {
        for (0..native.neighbor_capacity) |_| try t.expect(cache.tick(attempt * second).?.mac == null);
        try t.expect(cache.tick(attempt * second) == null);
    }
    address.bytes[15] = 1;
    try t.expect(cache.tick(3 * second) == null and !cache.waiting(address));
    try t.expectError(error.HostUnreachable, cache.resolve(address, 3 * second));
    try t.expect(cache.tick(4 * second) == null);
    var rows: [2]Entry = undefined;
    try t.expectEqual(0, cache.snapshot(&rows));
    cache.learn(address, .{ 1, 2, 3, 4, 5, 6 }, 4 * second);
    try t.expectEqual(0, cache.snapshot(&rows));
    cache.learn(address, .{ 2, 2, 3, 4, 5, 6 }, 4 * second);
    try t.expectEqual(1, cache.snapshot(&rows));
    try t.expectEqual(.stale, rows[0].state);
}
