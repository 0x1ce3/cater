//! Layer 3 PCI memory decoder transactions. Only the boot CPU may call
//! these routines, before drivers and secondary CPUs can touch a device.
//! Probes resume decoding only after verifying the original register images.
//! All allocations for a commit finish before the first register write.

const std = @import("std");
const layout = @import("pci_layout.zig");
const planner = @import("pci_resources.zig");
const Resource = planner.Resource;
const Span = planner.Span;
const Allocator = std.mem.Allocator;
// Downstream MMIO and upstream DMA require both bridge command bits.
// Endpoint bus mastering remains a driver decision after queue setup.
const bridge_enable: u16 = 6;
const decode_and_dma: u16 = 7;

fn probePair(cfg: anytype, offset: u8, low: u32, high: u32, wide: bool) !u64 {
    cfg.write(u32, offset, 0xffffffff);
    if (wide) cfg.write(u32, offset + 4, 0xffffffff);
    const lo = cfg.read(u32, offset);
    const hi: u64 = if (wide) cfg.read(u32, offset + 4) else 0;
    if (wide) cfg.write(u32, offset + 4, high);
    cfg.write(u32, offset, low);
    if (cfg.read(u32, offset) != low or (wide and cfg.read(u32, offset + 4) != high)) return error.RollbackFailed;
    return hi << 32 | lo;
}

fn restoreCommand(cfg: anytype, command: u16) !void {
    cfg.write(u16, 4, command);
    if (cfg.read(u16, 4) != command) return error.RollbackFailed;
}

/// Measure a type-0 or type-1 function with decoding and DMA stopped.
/// Unassigned memory BARs take part in planning. I/O ports remain untouched.
/// A caller passes the validated secondary bus for a bridge, zero otherwise.
pub fn measure(cfg: anytype, owner: usize, bus: u8, bridge: bool, secondary: u8, ranges: []const layout.Window, buf: *[7]Resource) ![]Resource {
    const command = cfg.read(u16, 4);
    cfg.write(u16, 4, command & ~decode_and_dma);
    const rows = measureStopped(cfg, owner, bus, bridge, secondary, ranges, buf) catch |err| {
        // Never re-enable a decoder that still holds the probe mask.
        if (err != error.RollbackFailed) try restoreCommand(cfg, command);
        return err;
    };
    try restoreCommand(cfg, command);
    return rows;
}

fn measureStopped(cfg: anytype, owner: usize, bus: u8, bridge: bool, secondary: u8, ranges: []const layout.Window, buf: *[7]Resource) ![]Resource {
    if (cfg.read(u16, 4) & decode_and_dma != 0) return error.DecodeActive;
    var count: usize = 0;
    const limit: u8 = if (bridge) 2 else 6;
    var slot: u8 = 0;
    while (slot < limit) : (slot += 1) {
        const offset = 0x10 + slot * 4;
        const low = cfg.read(u32, offset);
        if (low & 1 != 0) continue;
        const wide = low & 6 == 4;
        if (wide and slot + 1 >= limit) return error.InvalidBar;
        const high = if (wide) cfg.read(u32, offset + 4) else 0;
        const mask = try probePair(cfg, offset, low, high, wide);
        const raw = @as(u64, high) << 32 | low;
        if (try layout.Bar.measure(raw, mask)) |bar| {
            buf[count] = .{
                .owner = owner,
                .bus = bus,
                .kind = .bar,
                .slot = slot,
                .wide = wide,
                .prefetch = low & 8 != 0,
                .bytes = bar.size,
                .original = if (bar.base == 0) null else Span.init(bar.base, bar.size) orelse return error.InvalidBar,
            };
            count += 1;
        }
        if (wide) slot += 1;
    }
    // Expansion ROMs sometimes retain a firmware address with the enable
    // bit clear. Keep this space reserved even when execution is disabled.
    const rom_offset: u8 = if (bridge) 0x38 else 0x30;
    const rom = cfg.read(u32, rom_offset);
    const rom_base = rom & 0xfffff800;
    if (rom_base != 0 or rom & 1 != 0) {
        cfg.write(u32, rom_offset, 0xfffff800);
        const mask = cfg.read(u32, rom_offset) & 0xfffff800;
        cfg.write(u32, rom_offset, rom);
        if (cfg.read(u32, rom_offset) != rom) return error.RollbackFailed;
        if (mask == 0 or rom_base == 0) return error.InvalidRom;
        const size: u32 = ~mask + 1;
        if (!std.math.isPowerOfTwo(size) or rom_base & (size - 1) != 0) return error.InvalidRom;
        // EDK2 can leave the size mask in a disabled ROM register. An
        // actual placement at the top of 32-bit memory is still valid
        // if the host can translate it. Never discard an enabled decode.
        if (rom & 1 != 0 or rom_base != mask or layout.translate(ranges, rom_base, size) != null) {
            buf[count] = .{
                .owner = owner,
                .bus = bus,
                .kind = .rom,
                .original = Span.init(rom_base, size),
            };
            count += 1;
        }
    }
    if (bridge) {
        for ([_]bool{ false, true }) |prefetch| {
            const low = cfg.read(u32, if (prefetch) 0x24 else 0x20);
            const wide = prefetch and low & 1 == 1;
            const start = if (wide) cfg.read(u32, 0x28) else 0;
            const end = if (wide) cfg.read(u32, 0x2c) else 0;
            const window = try planner.bridgeSpan(low, start, end, wide);
            if (secondary == 0) {
                if (window != null) return error.InvalidBridge;
                continue;
            }
            buf[count] = .{
                .owner = owner,
                .bus = bus,
                .kind = .bridge,
                .secondary = secondary,
                .wide = wide,
                .prefetch = prefetch,
                .original = window,
            };
            count += 1;
        }
    }
    return buf[0..count];
}

const Write = struct {
    owner: usize,
    offset: u8,
    before: u32,
    after: u32,
};

fn addWrite(allocator: Allocator, changes: *std.ArrayList(Write), cfg: anytype, owner: usize, offset: u8, value: u32) !void {
    const old = cfg.read(u32, offset);
    if (old != value) try changes.append(allocator, .{ .owner = owner, .offset = offset, .before = old, .after = value });
}

const Command = struct {
    before: u16 = 0,
    after: u16 = 0,
    used: bool = false,
};

fn quiesce(devices: anytype, commands: []const Command) bool {
    var ok = true;
    for (commands, 0..) |cmd, i| {
        if (!cmd.used) continue;
        const cfg = devices[i].config;
        cfg.write(u16, 4, cmd.before & ~decode_and_dma);
        if (cfg.read(u16, 4) & decode_and_dma != 0) ok = false;
    }
    return ok;
}

fn resumeDecode(devices: anytype, commands: []const Command, rollback: bool) bool {
    // Children become ready before a parent can forward new traffic.
    var i = commands.len;
    var ok = true;
    while (i != 0) {
        i -= 1;
        const cmd = commands[i];
        if (!cmd.used) continue;
        const cfg = devices[i].config;
        const value = if (rollback) cmd.before else cmd.after;
        cfg.write(u16, 4, value);
        if (cfg.read(u16, 4) != value) ok = false;
    }
    return ok;
}

fn rollbackWrites(devices: anytype, changes: []const Write) bool {
    var i = changes.len;
    var ok = true;
    while (i != 0) {
        i -= 1;
        const change = changes[i];
        const cfg = devices[change.owner].config;
        cfg.write(u32, change.offset, change.before);
        if (cfg.read(u32, change.offset) != change.before) ok = false;
    }
    return ok;
}

/// Program the staged BARs and windows, then read each one back. On error
/// restore the old register images before restoring any command bits.
/// A device refusing rollback must remain quiescent and cannot be bound.
pub fn commit(allocator: Allocator, devices: anytype, resources: []const Resource) !void {
    const commands = try allocator.alloc(Command, devices.len);
    defer allocator.free(commands);
    @memset(commands, .{});
    var changes: std.ArrayList(Write) = .empty;
    defer changes.deinit(allocator);
    for (resources) |res| {
        const span = res.span orelse continue;
        const cfg = devices[res.owner].config;
        const forward = res.kind == .bridge and cfg.read(u16, 4) & bridge_enable != bridge_enable;
        if (!res.changed() and !forward) continue;
        const cmd = &commands[res.owner];
        if (!cmd.used) {
            const old = cfg.read(u16, 4);
            cmd.* = .{ .before = old, .after = old, .used = true };
        }
        switch (res.kind) {
            .bar => {
                const offset = 0x10 + res.slot * 4;
                const flags = cfg.read(u32, offset) & 15;
                if (res.wide) try addWrite(allocator, &changes, cfg, res.owner, offset + 4, @truncate(span.first >> 32));
                try addWrite(allocator, &changes, cfg, res.owner, offset, @as(u32, @truncate(span.first)) | flags);
            },
            .bridge => {
                cmd.after |= bridge_enable;
                if (res.wide) {
                    try addWrite(allocator, &changes, cfg, res.owner, 0x28, @truncate(span.first >> 32));
                    try addWrite(allocator, &changes, cfg, res.owner, 0x2c, @truncate(span.last >> 32));
                }
                const offset: u8 = if (res.prefetch) 0x24 else 0x20;
                try addWrite(allocator, &changes, cfg, res.owner, offset, planner.bridgeLow(span, res.wide));
            },
            .rom => unreachable,
        }
    }
    if (!quiesce(devices, commands)) {
        if (!resumeDecode(devices, commands, true)) return error.RollbackFailed;
        return error.DecodeActive;
    }
    for (changes.items, 0..) |change, i| {
        const cfg = devices[change.owner].config;
        cfg.write(u32, change.offset, change.after);
        if (cfg.read(u32, change.offset) == change.after) continue;
        if (!rollbackWrites(devices, changes.items[0 .. i + 1]) or !resumeDecode(devices, commands, true)) return error.RollbackFailed;
        return error.WriteRejected;
    }
    if (!resumeDecode(devices, commands, false)) {
        if (!quiesce(devices, commands) or !rollbackWrites(devices, changes.items) or !resumeDecode(devices, commands, true)) return error.RollbackFailed;
        return error.WriteRejected;
    }
}

const t = std.testing;

// Model only the writable address bits. A mock can reject a chosen dword
// and tracks whether any probe or update occurred while decoding was on.
const Mock = struct {
    words: [64]u32 = @splat(0),
    masks: [64]u32 = @splat(0),
    rejected: ?u8 = null,
    fail_restore: ?u8 = null,
    seen: bool = false,
    unsafe: bool = false,
    locked: bool = false,

    fn read(self: *Mock, comptime T: type, offset: u8) T {
        return @truncate(self.words[offset / 4]);
    }

    fn write(self: *Mock, comptime T: type, offset: u8, value: T) void {
        const index = offset / 4;
        if (self.fail_restore == offset) {
            if (self.seen) return;
            self.seen = true;
        }
        if (T == u16) {
            std.debug.assert(offset == 4);
            if (!self.locked) self.words[1] = (self.words[1] & 0xffff0000) | value;
            return;
        }
        if (self.words[1] & decode_and_dma != 0) self.unsafe = true;
        if (self.rejected == offset) return;
        const mask = self.masks[index];
        self.words[index] = (self.words[index] & ~mask) | (value & mask);
    }
};

const TestFunction = struct { config: *Mock };

test "PCI probe restores a mixed function with ROM, I/O and paired memory BARs" {
    var config: Mock = .{};
    config.words[1] = 0xcafe0407;
    config.words[4] = 0x4401;
    config.words[5] = 0x40100000;
    config.masks[5] = 0xfffff000;
    config.words[8] = 12;
    config.masks[8] = 0xffffc000;
    config.masks[9] = 0xffffffff;
    config.words[12] = 0x40200001;
    config.masks[12] = 0xfffc0001;
    const initial = config.words;
    var buf: [7]Resource = undefined;
    const rows = try measure(&config, 0, 1, false, 0, &.{}, &buf);
    try t.expectEqual(3, rows.len);
    try t.expectEqual(1, rows[0].slot);
    try t.expectEqual(0x40100000, rows[0].original.?.first);
    try t.expectEqual(4, rows[1].slot);
    try t.expect(rows[1].wide and rows[1].prefetch and rows[1].original == null);
    try t.expectEqual(0x4000, rows[1].bytes);
    try t.expectEqual(0x40000, rows[2].original.?.length());
    try t.expectEqual(initial, config.words);
    try t.expect(!config.unsafe);
    config.masks[5] = 0xffffa000;
    try t.expectError(error.InvalidBar, measure(&config, 0, 1, false, 0, &.{}, &buf));
    try t.expectEqual(initial, config.words);
    config.locked = true;
    try t.expectError(error.DecodeActive, measure(&config, 0, 1, false, 0, &.{}, &buf));
    try t.expect(!config.unsafe);
}

test "PCI probes leave decoding off when a BAR, ROM or command refuses restoration" {
    for ([_]u8{ 4, 0x14, 0x20, 0x24, 0x30 }) |offset| {
        var cfg: Mock = .{ .fail_restore = offset };
        cfg.words[1] = 0xcafe0407;
        cfg.words[5] = 0x40100000;
        cfg.masks[5] = 0xfffff000;
        cfg.words[8] = 12;
        cfg.masks[8] = 0xffffc000;
        cfg.masks[9] = 0xffffffff;
        cfg.words[12] = 0x40200001;
        cfg.masks[12] = 0xfffc0001;
        var buf: [7]Resource = undefined;
        try t.expectError(error.RollbackFailed, measure(&cfg, 0, 0, false, 0, &.{}, &buf));
        try t.expectEqual(0xcafe0400, cfg.words[1]);
        try t.expect(!cfg.unsafe);
    }
}

test "PCI failed low BAR write restores the high half, sibling BAR and parent bridge" {
    var port: Mock = .{};
    port.words[1] = 0x35700000;
    port.words[8] = 0x0000fff0;
    port.words[9] = 0x0001fff1;
    port.masks[8] = 0xfff0fff0;
    port.masks[9] = 0xfff0fff0;
    port.masks[10] = 0xffffffff;
    port.masks[11] = 0xffffffff;
    var endpoint: Mock = .{};
    endpoint.words[1] = 0x49200407;
    endpoint.masks[5] = 0xfffff000;
    endpoint.words[8] = 12;
    endpoint.masks[8] = 0xffffc000;
    endpoint.masks[9] = 0xffffffff;
    const original_port = port.words;
    const original_endpoint = endpoint.words;
    const devices = [_]TestFunction{ .{ .config = &port }, .{ .config = &endpoint } };
    var p: [7]Resource = undefined;
    var e: [7]Resource = undefined;
    const pp = try measure(&port, 0, 0, true, 1, &.{}, &p);
    const ep = try measure(&endpoint, 1, 1, false, 0, &.{}, &e);
    try t.expect(pp.len == 2 and ep.len == 2);
    var rows = [_]Resource{ pp[0], pp[1], ep[0], ep[1] };
    rows[0].span = Span.init(0x40000000, 0x100000);
    rows[1].span = Span.init(0x410000000, 0x100000);
    rows[2].span = Span.init(0x40000000, 4096);
    rows[3].span = Span.init(0x410004000, 16384);
    endpoint.rejected = 0x20;
    try t.expectError(error.WriteRejected, commit(t.allocator, &devices, &rows));
    try t.expectEqual(original_port, port.words);
    try t.expectEqual(original_endpoint, endpoint.words);
    endpoint.rejected = null;
    try commit(t.allocator, &devices, &rows);
    try t.expectEqual(0x35700006, port.words[1]);
    try t.expectEqual(0x40004000, port.words[8]);
    try t.expectEqual(0x10011001, port.words[9]);
    try t.expectEqual(4, port.words[10]);
    try t.expectEqual(4, port.words[11]);
    try t.expectEqual(0x40000000, endpoint.words[5]);
    try t.expectEqual(0x1000400c, endpoint.words[8]);
    try t.expectEqual(4, endpoint.words[9]);
    try t.expectEqual(original_endpoint[1], endpoint.words[1]);
    try t.expect(!port.unsafe and !endpoint.unsafe);
}

test "PCI write preparation fails without installing a partial mapping" {
    var config: Mock = .{};
    config.masks[4] = 0xfffff000;
    config.words[1] = 7;
    const devices = [_]TestFunction{.{ .config = &config }};
    const rows = [_]Resource{.{
        .kind = .bar,
        .owner = 0,
        .bus = 0,
        .bytes = 4096,
        .span = Span.init(0x50000000, 4096),
    }};
    var buf: [@sizeOf(Command) + 2]u8 align(@alignOf(Command)) = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    try t.expectError(error.OutOfMemory, commit(fixed.allocator(), &devices, &rows));
    try t.expectEqual(0, config.words[4]);
    try t.expectEqual(7, config.words[1]);
    config.locked = true;
    try t.expectError(error.DecodeActive, commit(t.allocator, &devices, &rows));
    try t.expect(!config.unsafe);
}

test "PCI ignores only a disabled ROM probe mask outside the host windows" {
    var config: Mock = .{};
    config.words[12] = 0xffff8000;
    config.masks[12] = 0xffff8001;
    var buf: [7]Resource = undefined;
    const high = [_]u8{
        2, 0, 0, 0, 0,    0,    0, 0, 0xff, 0xff, 0, 0,
        0, 0, 0, 0, 0xff, 0xff, 0, 0, 0,    0,    0, 0,
        0, 1, 0, 0,
    };
    try t.expectEqual(0, (try measure(&config, 0, 0, false, 0, &.{}, &buf)).len);
    const windows = try layout.parseWindows(t.allocator, &high);
    defer t.allocator.free(windows);
    try t.expectEqual(1, (try measure(&config, 0, 0, false, 0, windows, &buf)).len);
    try t.expectEqual(0xffff8000, config.words[12]);
    config.words[12] |= 1;
    try t.expectEqual(1, (try measure(&config, 0, 0, false, 0, &.{}, &buf)).len);
    try t.expectEqual(0xffff8001, config.words[12]);
    config.words[12] = 0x41000000;
    try t.expectEqual(1, (try measure(&config, 0, 0, false, 0, &.{}, &buf)).len);
}
