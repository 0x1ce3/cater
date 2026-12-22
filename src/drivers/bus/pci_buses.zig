//! Layer 3 PCI bus enumeration. The boot CPU alone may forward
//! configuration transactions. Reserve complete firmware ranges before
//! opening a new bridge and keep parent routes live through rollback.

const std = @import("std");
const layout = @import("pci_layout.zig");
const native = @import("../../abi/native.zig");
const BusRange = layout.BusRange;
const Topology = layout.Topology;
const numbers = 0x18;
const latency = 0xff000000;
const reset = 0x40;

fn width(range: BusRange) u16 {
    return @as(u16, range.last) + 1 - range.first;
}

// Leave large gaps for switches. If a subtree outgrows a gap we retry
// that subtree in a strictly larger one. Equal lengths favor low numbers.
fn gap(topology: *const Topology, bus: u8, larger_than: u16) ?BusRange {
    const last = if (bus == topology.buses.first) topology.buses.last else topology.limits[bus];
    var best: ?BusRange = null;
    var first = @as(u16, bus) + 1;
    var cursor = first;
    while (cursor <= @as(u16, last) + 1) : (cursor += 1) {
        if (cursor <= last) {
            const parent = topology.upstream[cursor] orelse continue;
            if (parent.bus != bus) continue;
        }
        if (cursor - first > larger_than and (best == null or cursor - first < width(best.?))) {
            best = .{ .first = @intCast(first), .last = @intCast(cursor - 1) };
        }
        if (cursor > last) break;
        cursor = topology.limits[cursor];
        first = cursor + 1;
    }
    return best;
}

fn write(device: anytype, range: BusRange) !void {
    const value = (device.bus_before.? & latency) | device.location.bus |
        (@as(u32, range.first) << 8) | (@as(u32, range.last) << 16);
    const cfg = device.config;
    if (cfg.read(u32, numbers) != value) {
        cfg.write(u32, numbers, value);
        if (cfg.read(u32, numbers) != value) return error.BusWriteRejected;
    }
    const res = &device.entry.resources;
    res.secondary = range.first;
    res.subordinate = range.last;
    res.flags |= native.PciResources.bus_assigned;
}

fn open(host: anytype, index: usize, range: BusRange) !void {
    const device = &host.devices.items[index];
    const bdf = device.location;
    try host.topology.attach(bdf, bdf.bus, range.first, range.last);
    if (device.bus_before == null) device.bus_before = device.config.read(u32, numbers);
    try write(device, range);
}

fn undo(devices: anytype) !void {
    var ok = true;
    var i = devices.len;
    while (i != 0) {
        i -= 1;
        const device = &devices[i];
        const old = device.bus_before orelse continue;
        device.config.write(u32, numbers, old);
        if (device.config.read(u32, numbers) != old) ok = false;
        device.bus_before = null;
    }
    if (!ok) return error.BusRollbackFailed;
}

/// Reverse the journal on discovery or memory assignment failure. A
/// rolled-back path invalidates all configuration pointers below it.
pub fn rollback(host: anytype) !void {
    defer {
        host.devices.clearRetainingCapacity();
        host.topology = .{ .buses = host.topology.buses };
    }
    try undo(host.devices.items);
}

const Frame = struct {
    bus: u8,
    high: u8,
    owner: ?usize,
    start: usize,
    next: usize,
    end: usize,

    fn enter(host: anytype, comptime scanBus: anytype, bus: u8, owner: ?usize) !Frame {
        const first = host.devices.items.len;
        try scanBus(host, bus);
        // A later slot can already own the numbers an earlier slot needs.
        for (host.devices.items[first..]) |*device| {
            if (device.entry.info.header_type != 1) continue;
            const cfg = device.config;
            if (cfg.read(u16, 0x3e) & reset != 0) return error.BusInReset;
            const old = cfg.read(u32, numbers);
            const res = &device.entry.resources;
            res.secondary = @truncate(old >> 8);
            res.subordinate = @truncate(old >> 16);
            try host.topology.attach(device.location, @truncate(old), res.secondary, res.subordinate);
        }
        return .{ .bus = bus, .high = bus, .owner = owner, .start = first, .next = first, .end = host.devices.items.len };
    }
};

// Depth-first discovery makes every speculative subtree a suffix of
// the device list. A failed subtree has exclusive use of its bus range.
fn retry(host: anytype, comptime scanBus: anytype, stack: []Frame) !usize {
    var depth = stack.len;
    while (depth > 1) : (depth -= 1) {
        const frame = stack[depth - 1];
        const index = frame.owner.?;
        const device = &host.devices.items[index];
        // Relocating a parent cannot enlarge a fixed child window.
        if (device.bus_before == null) break;
        const current = BusRange{ .first = frame.bus, .last = host.topology.limits[frame.bus] };
        const range = gap(&host.topology, device.location.bus, width(current)) orelse continue;
        try undo(host.devices.items[frame.start..]);
        host.devices.shrinkRetainingCapacity(frame.start);
        const end = @as(usize, current.last) + 1;
        @memset(host.topology.upstream[current.first..end], null);
        @memset(host.topology.limits[current.first..end], 0);
        try open(host, index, range);
        stack[depth - 1] = try Frame.enter(host, scanBus, range.first, index);
        return depth;
    }
    return error.NoBusNumbers;
}

/// Visit the host and each reachable secondary bus. The callback appends
/// every function on one bus and can reallocate the device list. Keep
/// indices across calls and retain the journal until memory setup succeeds.
pub fn scan(host: anytype, comptime scanBus: anytype) !void {
    const root = host.topology.buses;
    const stack = try host.allocator.alloc(Frame, width(root));
    defer host.allocator.free(stack);
    stack[0] = try Frame.enter(host, scanBus, root.first, null);
    var depth: usize = 1;
    while (depth > 0) {
        const frame = &stack[depth - 1];
        if (frame.next == frame.end) {
            depth -= 1;
            const index = frame.owner orelse break;
            const device = &host.devices.items[index];
            if (device.bus_before != null) {
                try write(device, .{ .first = frame.bus, .last = frame.high });
                host.topology.limits[frame.bus] = frame.high;
            }
            const parent = &stack[depth - 1];
            parent.high = @max(parent.high, device.entry.resources.subordinate);
            continue;
        }
        const index = frame.next;
        frame.next += 1;
        const device = &host.devices.items[index];
        if (device.entry.info.header_type != 1) continue;
        if (device.entry.resources.secondary == 0) {
            const range = gap(&host.topology, frame.bus, 0) orelse {
                depth = try retry(host, scanBus, stack[0..depth]);
                continue;
            };
            try open(host, index, range);
        }
        const child = device.entry.resources.secondary;
        stack[depth] = try Frame.enter(host, scanBus, child, index);
        depth += 1;
    }
}

const t = std.testing;
const Mock = struct {
    parent: ?*Mock = null,
    value: u32 = 0,
    control: u16 = 0,
    writes: usize = 0,
    reject: usize = 0,

    fn checkRoute(self: *Mock) void {
        // No read or write is possible after a parent is detached.
        var cursor = self.parent;
        while (cursor) |node| : (cursor = node.parent) {
            std.debug.assert(node.value & 0xff00 != 0);
        }
    }

    fn read(self: *Mock, comptime T: type, offset: u8) T {
        self.checkRoute();
        if (T == u16) {
            std.debug.assert(offset == 0x3e);
            return self.control;
        }
        std.debug.assert(T == u32 and offset == numbers);
        return self.value;
    }

    fn write(self: *Mock, comptime T: type, offset: u8, value: T) void {
        self.checkRoute();
        std.debug.assert(T == u32 and offset == numbers);
        self.writes += 1;
        if (self.writes != self.reject) self.value = value;
    }
};

const Fixture = struct {
    const Device = struct {
        config: *Mock,
        location: layout.Bdf,
        bus_before: ?u32 = null,
        entry: struct {
            info: struct { header_type: u8 = 1 } = .{},
            resources: native.PciResources = .{},
        } = .{},
    };

    allocator: std.mem.Allocator = t.allocator,
    topology: Topology,
    nodes: []Mock,
    devices: std.ArrayList(Device) = .empty,

    fn init(nodes: []Mock, first: u8, last: u8) Fixture {
        return .{ .nodes = nodes, .topology = .{ .buses = .{ .first = first, .last = last } } };
    }

    fn scanBus(self: *Fixture, bus: u8) !void {
        var origin: ?*Mock = null;
        if (self.topology.upstream[bus]) |upstream| {
            for (self.devices.items) |d| {
                if (std.meta.eql(d.location, upstream)) origin = d.config;
            }
            if (origin == null or @as(u8, @truncate(origin.?.value >> 8)) != bus) return error.NoForwarding;
        }
        for (self.nodes, 0..) |*node, i| {
            if (node.parent != origin) continue;
            try self.devices.append(self.allocator, .{
                .config = node,
                .location = .{ .bus = bus, .slot = @truncate(i), .function = 0 },
            });
        }
    }

    fn deinit(self: *Fixture) void {
        self.devices.deinit(self.allocator);
    }
};

test "PCI numbers a nested tree after reserving all configured siblings" {
    var nodes = [_]Mock{ .{ .value = 0x5a000000 }, .{ .value = 0x00080604 }, .{}, .{}, .{} };
    nodes[2].parent = &nodes[0];
    nodes[3].parent = &nodes[1];
    var f = Fixture.init(&nodes, 4, 17);
    defer f.deinit();
    try scan(&f, Fixture.scanBus);
    // The first trial at 5 cannot hold both bridges. The subtree moves
    // to 9-10 and a later leaf can still take the one remaining low bus.
    try t.expectEqual(0x5a0a0904, nodes[0].value);
    try t.expectEqual(0, nodes[1].writes);
    try t.expectEqual(0x000a0a09, nodes[2].value);
    try t.expectEqual(0x00070706, nodes[3].value);
    try t.expectEqual(0x00050504, nodes[4].value);
    try t.expectEqual(5, f.devices.items.len);
    try t.expectEqual(10, f.topology.limits[9]);
    try t.expectEqual(8, f.topology.limits[6]);
    try t.expectEqual(2, f.topology.upstream[10].?.slot);
    try t.expectEqual(4, f.topology.upstream[5].?.slot);
    for (f.devices.items) |device| {
        const res = device.entry.resources;
        try t.expectEqual(device.config != &nodes[1], res.flags & native.PciResources.bus_assigned != 0);
        try t.expectEqual(res.subordinate, f.topology.limits[res.secondary]);
    }
    // Simulate a late failure during memory assignment.
    try rollback(&f);
    try t.expectEqual(0, f.devices.items.len);
    for (f.topology.upstream) |parent| try t.expect(parent == null);
    try t.expectEqual(0x5a000000, nodes[0].value);
    try t.expectEqual(0x00080604, nodes[1].value);
    for (nodes[2..]) |node| try t.expectEqual(0, node.value);
}

test "PCI retries a fragmented path without leaving old subordinate routes" {
    var nodes = [_]Mock{ .{}, .{ .value = 0x00040300 }, .{}, .{}, .{} };
    nodes[2].parent = &nodes[0];
    nodes[3].parent = &nodes[2];
    var f = Fixture.init(&nodes, 0, 10);
    defer f.deinit();
    try scan(&f, Fixture.scanBus);
    try t.expectEqual(0x00070500, nodes[0].value);
    try t.expectEqual(0x00070605, nodes[2].value);
    try t.expectEqual(0x00070706, nodes[3].value);
    try t.expectEqual(0x00010100, nodes[4].value);
    try t.expect(f.topology.upstream[2] == null);
    try t.expectEqual(0, f.topology.limits[2]);
    try t.expectEqual(5, f.devices.items.len);
    try rollback(&f);
    try t.expectEqual(0, nodes[2].value);
}

test "PCI rejects malformed numbering or reset before opening a sibling" {
    var nodes = [_]Mock{ .{}, .{}, .{} };
    var f = Fixture.init(&nodes, 0, 16);
    defer f.deinit();
    for ([_]u32{ 0x00040301, 0x00040000, 0x00000300, 0x00020300, 0x00110300 }) |bad| {
        nodes[2].value = bad;
        try t.expectError(error.InvalidBridge, scan(&f, Fixture.scanBus));
        try rollback(&f);
    }
    nodes[1].value = 0x00040100;
    nodes[2].value = 0x00050400;
    try t.expectError(error.ConflictingBuses, scan(&f, Fixture.scanBus));
    try rollback(&f);
    nodes[2].control = reset;
    try t.expectError(error.BusInReset, scan(&f, Fixture.scanBus));
    try rollback(&f);
    for (nodes) |node| try t.expectEqual(0, node.writes);
}

test "PCI preserves ancestor reservations on exhaustion and unwinds failed readback" {
    var nodes = [_]Mock{ .{ .value = 0x00030200 }, .{}, .{} };
    nodes[1].parent = &nodes[0];
    nodes[2].parent = &nodes[1];
    var f = Fixture.init(&nodes, 0, 255);
    defer f.deinit();
    try t.expectError(error.NoBusNumbers, scan(&f, Fixture.scanBus));
    try rollback(&f);
    try t.expectEqual(0, nodes[0].writes);
    try t.expectEqual(0, nodes[1].value);
    try t.expectEqual(0, nodes[2].writes);
    nodes[0].value = 0;
    nodes[2].reject = 1;
    try t.expectError(error.BusWriteRejected, scan(&f, Fixture.scanBus));
    try rollback(&f);
    for (nodes) |node| try t.expectEqual(0, node.value);
    nodes[0].reject = nodes[0].writes + 2;
    try t.expectError(error.BusWriteRejected, scan(&f, Fixture.scanBus));
    try rollback(&f);
    for (nodes) |node| try t.expectEqual(0, node.value);
    try scan(&f, Fixture.scanBus);
    nodes[2].reject = nodes[2].writes + 1;
    try t.expectError(error.BusRollbackFailed, rollback(&f));
    try t.expectEqual(0, nodes[0].value);
    try t.expectEqual(0, nodes[1].value);
    try t.expectEqual(0, f.devices.items.len);
}

test "PCI reaches the last bus without wrapping or recursing on the kernel stack" {
    var nodes: [255]Mock = @splat(.{});
    for (nodes[1..], 0..) |*node, i| node.parent = &nodes[i];
    var f = Fixture.init(&nodes, 0, 255);
    defer f.deinit();
    try scan(&f, Fixture.scanBus);
    try t.expectEqual(255, f.devices.items.len);
    try t.expectEqual(0x00ff0100, nodes[0].value);
    try t.expectEqual(0x00fffffe, nodes[254].value);
    try rollback(&f);
    for (nodes) |node| try t.expectEqual(0, node.value);
    f.topology.buses.first = 255;
    try t.expectError(error.NoBusNumbers, scan(&f, Fixture.scanBus));
    try rollback(&f);
}

fn checkAllocations(allocator: std.mem.Allocator) !void {
    var nodes: [16]Mock = @splat(.{});
    for (nodes[1..], 0..) |*node, i| node.parent = &nodes[i];
    var f = Fixture.init(&nodes, 0, 255);
    defer f.deinit();
    f.allocator = allocator;
    const result = scan(&f, Fixture.scanBus);
    try rollback(&f);
    for (nodes) |node| try t.expectEqual(0, node.value);
    return result;
}

test "PCI bus discovery can roll back every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, checkAllocations, .{});
}

test "PCI finds every usable chain length among fragmented firmware reservations" {
    // Enumerate every reservation bitmap in a small range ending at 255.
    // An independent linear scan gives the longest run of free numbers.
    for (0..256) |mask| {
        var longest: usize = 0;
        var run: usize = 0;
        for (0..8) |bit| {
            if ((mask >> @intCast(bit)) & 1 != 0) run = 0 else run += 1;
            longest = @max(longest, run);
        }
        for (1..10) |length| {
            var nodes: [17]Mock = @splat(.{});
            for (nodes[1..length], 0..) |*node, i| node.parent = &nodes[i];
            var count = length;
            for (0..8) |bit| {
                if ((mask >> @intCast(bit)) & 1 == 0) continue;
                const number: u32 = @intCast(248 + bit);
                nodes[count].value = (number << 16) | (number << 8) | 247;
                count += 1;
            }
            var f = Fixture.init(nodes[0..count], 247, 255);
            defer f.deinit();
            const result = scan(&f, Fixture.scanBus);
            if (longest < length) {
                try t.expectError(error.NoBusNumbers, result);
            } else {
                try result;
                const start = (nodes[0].value >> 8) & 255;
                try t.expect(start >= 248 and start + length <= 256);
                try t.expectEqual(start + length - 1, nodes[0].value >> 16);
                for (0..length) |i| try t.expect((mask >> @intCast(start + i - 248)) & 1 == 0);
            }
            try rollback(&f);
            for (nodes[0..length]) |node| try t.expectEqual(0, node.value);
            for (nodes[length..count]) |node| try t.expectEqual(0, node.writes);
        }
    }
}
