//! Layer 3 IPv4 datagram ports and bounded receive queues.
//! The interface mutex serializes lookup, binding and queue mutation.
//! Final file release only publishes a flag, even in non-sleepable contexts.

const std = @import("std");
const native = @import("../../abi/native.zig");
const max_payload = native.udp_max_payload;

/// IPv4 socket address in host byte order.
pub const Address = struct { ip: u32, port: u16 };

/// One complete datagram. A zero length is distinct from an empty queue.
pub const Packet = struct {
    source: Address,
    len: usize,
    data: [max_payload]u8,
};

/// A file pins the endpoint, including its reserved head during usercopy.
pub const Endpoint = struct {
    local: Address,
    dropped: std.atomic.Value(bool) = .init(false),
    reading: bool = false,
    // A nonblocking send on a cold route retains no caller payload.
    resolving: ?u32 = null,
    retry_us: u64 = 0,

    packets: [4]Packet = undefined,
    first: usize = 0,
    count: usize = 0,

    /// A lost reply permits another attempt after the ARP retry interval.
    pub fn writable(self: *const Endpoint, now: u64) bool {
        return self.resolving == null or now >= self.retry_us;
    }

    fn push(self: *Endpoint, source: Address, bytes: []const u8) void {
        // Drop a new arrival on overflow. The oldest packet may be in use
        // by a reader copying to userspace without the interface mutex.
        if (self.count == self.packets.len or bytes.len > max_payload) return;
        const packet = &self.packets[(self.first + self.count) % self.packets.len];
        packet.source = source;
        packet.len = bytes.len;
        @memcpy(packet.data[0..bytes.len], bytes);
        self.count += 1;
    }

    /// Borrows the oldest packet until the single reader calls pop.
    pub fn peek(self: *const Endpoint) ?*const Packet {
        return if (self.count == 0) null else &self.packets[self.first];
    }

    /// Total payload bytes across the occupied ring positions.
    pub fn queuedBytes(self: *const Endpoint) u16 {
        var total: u16 = 0;
        for (0..self.count) |i| total += @intCast(self.packets[(self.first + i) % self.packets.len].len);
        return total;
    }

    /// Consumes one packet including any tail truncated by the caller.
    pub fn pop(self: *Endpoint) void {
        std.debug.assert(self.count != 0);
        self.first = (self.first + 1) % self.packets.len;
        self.count -= 1;
    }

    /// Hands storage back to the table. The caller must not touch it again.
    pub fn release(self: *Endpoint) void {
        self.dropped.store(true, .release);
    }
};

/// Exclusive port ownership on one interface. Port 68 belongs to DHCP.
pub const Table = struct {
    slots: [native.udp_capacity]?*Endpoint = @splat(null),
    cursor: u16 = 49152,

    fn find(self: *const Table, port: u16) ?*Endpoint {
        for (self.slots) |slot| {
            const ep = slot orelse continue;
            if (ep.local.port == port) return ep;
        }
        return null;
    }

    /// Allocates an ephemeral source port for sockets and native queries.
    pub fn ephemeral(self: *Table, reserved: u16) u16 {
        // At most 16 bound sockets and one pending native UDP request.
        while (true) {
            const port = self.cursor;
            self.cursor = if (port == 65535) 49152 else port + 1;
            if (port != reserved and self.find(port) == null) return port;
        }
    }

    /// Reaps closed ports before checking for conflicts, allowing immediate reuse.
    pub fn bind(self: *Table, allocator: std.mem.Allocator, requested: Address, interface: u32, reserved: u16) !*Endpoint {
        self.reap(allocator);
        if (requested.ip != 0 and requested.ip != interface) return error.AddressNotAvailable;
        const port = requested.port;
        if (port != 0 and (port == 68 or port == reserved or self.find(port) != null)) return error.AddressInUse;
        for (&self.slots) |*slot| {
            if (slot.* != null) continue;
            const ep = try allocator.create(Endpoint);
            ep.* = .{ .local = .{ .ip = requested.ip, .port = if (port == 0) self.ephemeral(reserved) else port } };
            slot.* = ep;
            return ep;
        }
        return error.NoBufferSpace;
    }

    /// Reports whether the timer can stop reaping after a device failure.
    pub fn empty(self: *const Table) bool {
        for (self.slots) |slot| if (slot != null) return false;
        return true;
    }

    /// Releases dropped endpoints under the interface mutex.
    pub fn reap(self: *Table, allocator: std.mem.Allocator) void {
        for (&self.slots) |*slot| {
            const ep = slot.* orelse continue;
            if (ep.dropped.load(.acquire)) {
                slot.* = null;
                allocator.destroy(ep);
            }
        }
    }

    /// Delivers a validated local datagram to its port, if bound.
    pub fn deliver(self: *const Table, dest: Address, source: Address, bytes: []const u8) void {
        const ep = self.find(dest.port) orelse return;
        if (ep.local.ip != 0 and ep.local.ip != dest.ip) return;
        ep.push(source, bytes);
    }
};

test "UDP ports exclude DHCP, pending queries and other binds until final release" {
    const t = std.testing;
    var table: Table = .{};
    const local: Address = .{ .ip = 0, .port = 49152 };
    const ep = try table.bind(t.allocator, local, 1, 0);
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 1, .port = local.port }, 1, 0));
    try t.expectError(error.AddressNotAvailable, table.bind(t.allocator, .{ .ip = 2, .port = 9000 }, 1, 0));
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 0, .port = 68 }, 1, 0));
    try t.expectError(error.AddressInUse, table.bind(t.allocator, .{ .ip = 0, .port = 8000 }, 1, 8000));
    table.cursor = 65535;
    try t.expectEqual(65535, table.ephemeral(0));
    try t.expectEqual(49154, table.ephemeral(49153));
    ep.release();
    const next = try table.bind(t.allocator, local, 1, 0);
    try t.expect(next.peek() == null);
    next.release();
    table.reap(t.allocator);
}

test "UDP queue preserves packet boundaries, empty packets and the head on overflow" {
    const t = std.testing;
    var table: Table = .{};
    const dest: Address = .{ .ip = 1, .port = 7000 };
    const src: Address = .{ .ip = 2, .port = 8000 };
    const ep = try table.bind(t.allocator, dest, 1, 0);
    defer {
        ep.release();
        table.reap(t.allocator);
    }
    table.deliver(.{ .ip = 3, .port = dest.port }, src, "wrong address");
    table.deliver(src, dest, "wrong port");
    try t.expect(ep.peek() == null);
    for ([_][]const u8{ "first", "", "third", "fourth", "overflow" }) |msg| table.deliver(dest, src, msg);
    try t.expectEqual(16, ep.queuedBytes());
    try t.expectEqual(src, ep.peek().?.source);
    try t.expectEqualStrings("first", ep.peek().?.data[0..ep.peek().?.len]);
    ep.pop();
    table.deliver(dest, src, "wrap");
    try t.expectEqual(15, ep.queuedBytes());
    for ([_][]const u8{ "", "third", "fourth", "wrap" }) |msg| {
        const pkt = ep.peek().?;
        try t.expectEqualStrings(msg, pkt.data[0..pkt.len]);
        ep.pop();
    }
    try t.expect(ep.peek() == null);
}

test "UDP endpoint count is bounded and reusable" {
    const t = std.testing;
    var table: Table = .{};
    const any: Address = .{ .ip = 0, .port = 0 };
    for (0..table.slots.len) |_| _ = try table.bind(t.allocator, any, 0, 0);
    try t.expectError(error.NoBufferSpace, table.bind(t.allocator, any, 0, 0));
    for (table.slots) |slot| slot.?.release();
    table.reap(t.allocator);
    for (table.slots) |slot| try t.expect(slot == null);
}
