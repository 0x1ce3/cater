//! Layer 3 external interrupt routing. Firmware properties are borrowed
//! during boot. Only validated line numbers, context indices and typed
//! address ranges survive device discovery. No MMIO or CSR access here.

const std = @import("std");
const addr = @import("../../mm/addr.zig");
const Kind = @import("../../abi/native.zig").IrqKind;
const cell = std.mem.readInt;

/// Shared device tree interrupt domain for UART, VirtIO and PCI INTx.
pub const Routing = struct {
    phandle: u32 = 0,
    sources: u16 = 0,
    cells: u8 = 0,
    address_cells: u8 = 0,

    /// Accept only the declared domain and supported high-level wires.
    pub fn decode(self: Routing, parent: u32, spec: []const u8) ?u32 {
        if (self.phandle == 0 or self.phandle == 0xffffffff or parent != self.phandle or self.cells < 1 or self.cells > 3) return null;
        if (spec.len != @as(usize, self.cells) * 4) return null;
        if (self.cells == 3) {
            if (cell(u32, spec[0..4], .big) != 0) return null;
            const spi = cell(u32, spec[4..8], .big);
            const trigger = cell(u32, spec[8..12], .big);
            if ((trigger != 1 and trigger != 4) or spi > 987 or spi + 32 > self.sources) return null;
            return spi + 32;
        }
        if (self.cells == 2 and cell(u32, spec[4..8], .big) != 4) return null;
        const id = cell(u32, spec[0..4], .big);
        return if (id > 0 and id <= self.sources) id else null;
    }
};

/// Match the CPU-local controller phandle with supervisor external
/// interrupt 9. Disabled machine-mode entries still occupy a context.
pub fn context(extended: []const u8, handle: u32) ?u16 {
    if (handle == 0 or handle == 0xffffffff or extended.len % 8 != 0) return null;
    var found: ?u16 = null;
    var pos: usize = 0;
    while (pos < extended.len) : (pos += 8) {
        const target = cell(u32, extended[pos..][0..4], .big);
        const code = cell(u32, extended[pos + 4 ..][0..4], .big);
        if (target != handle or code != 9) continue;
        if (found != null or pos / 8 > 0x3fff) return null;
        found = @intCast(pos / 8);
    }
    return found;
}

/// Recognize the supervisor interrupt architecture as a distinct ISA token.
pub fn hasSupervisorAia(extensions: ?[]const u8, isa: ?[]const u8) bool {
    var tokens = if (extensions) |names|
        std.mem.tokenizeScalar(u8, names, 0)
    else
        std.mem.tokenizeScalar(u8, std.mem.sliceTo(isa orelse return false, 0), '_');
    while (tokens.next()) |name| if (std.mem.eql(u8, name, "ssaia")) return true;
    return false;
}

/// Required bytes from the start of a controller through the highest
/// register accessed for this firmware-defined supervisor context.
pub fn extent(kind: Kind, index: u16, sources: u32) ?u64 {
    if (sources == 0 or sources > 1023 or index > 0x3fff) return null;
    return switch (kind) {
        .gicv3 => 0x10000,
        .ioapic => 0x14,
        .plic => 0x20_0000 + @as(u64, index) * 0x1000 + 8,
        .aplic => 0x4000 + @as(u64, index) * 32 + 32,
        .imsic => 0x3004 + @as(u64, sources) * 4,
    };
}

/// Supervisor message files in one contiguous hart group. Each hart's
/// guest files follow its supervisor page and affect the address stride.
pub const Files = struct {
    handle: u32,
    base: addr.PhysAddr,
    size: u64,
    guest_bits: u8,
    identities: u16,

    /// Check the guest stride and the complete page before forming an MSI address.
    pub fn page(self: Files, index: u16) ?addr.PhysAddr {
        if (self.handle == 0 or self.handle == 0xffffffff or self.guest_bits > 6 or index > 0x3fff or
            self.identities < 63 or self.identities > 2047 or self.identities & 63 != 63) return null;
        const stride = @as(u64, 4096) << @intCast(self.guest_bits);
        if (!self.base.isAligned(stride) or self.size < stride or self.size % stride != 0 or
            self.base.value > std.math.maxInt(u64) - (self.size - 1)) return null;
        const offset = stride * index;
        if (offset > self.size - stride) return null;
        return self.base.add(offset);
    }
};

const t = std.testing;

fn cells(comptime len: usize, values: [len]u32) [4 * len]u8 {
    var result: [4 * len]u8 = undefined;
    for (values, 0..) |value, i| std.mem.writeInt(u32, result[i * 4 ..][0..4], value, .big);
    return result;
}

test "external wires require the declared line width, parent and trigger" {
    const legacy: Routing = .{ .phandle = 9, .cells = 1, .sources = 95 };
    const aia: Routing = .{ .phandle = 12, .cells = 2, .sources = 96 };
    const serial = cells(2, .{ 10, 4 });
    try t.expectEqual(10, legacy.decode(9, serial[0..4]).?);
    try t.expectEqual(10, aia.decode(12, &serial).?);
    try t.expect(legacy.decode(9, &serial) == null);
    try t.expect(aia.decode(12, serial[0..4]) == null);
    try t.expect(aia.decode(10, &serial) == null);
    try t.expect(aia.decode(12, &cells(2, .{ 10, 1 })) == null);
    try t.expect(aia.decode(12, &cells(2, .{ 0, 4 })) == null);
    try t.expect(aia.decode(12, &cells(2, .{ 97, 4 })) == null);
    try t.expectEqual(96, aia.decode(12, &cells(2, .{ 96, 4 })).?);
}

test "supervisor context order is independent of hart IDs and disabled entries" {
    const mixed = cells(8, .{ 6, 0xffffffff, 6, 9, 8, 11, 8, 9 });
    try t.expectEqual(3, context(&mixed, 8).?);
    try t.expectEqual(1, context(&mixed, 6).?);
    try t.expect(context(mixed[0..30], 6) == null);
    try t.expect(context(&mixed, 7) == null);
    try t.expect(context(&cells(2, .{ 0xffffffff, 9 }), 0xffffffff) == null);
    try t.expect(context(&cells(4, .{ 6, 9, 6, 9 }), 6) == null);
    try t.expect(context(&cells(2, .{ 6, 11 }), 6) == null);
    try t.expectEqual(0x203008, extent(.plic, 3, 95).?);
    try t.expectEqual(0x4080, extent(.aplic, 3, 96).?);
    try t.expectEqual(0x3184, extent(.imsic, 3, 96).?);
    try t.expect(extent(.aplic, 0, 1024) == null);
    try t.expect(extent(.imsic, 0, 0) == null);
}

test "supervisor interrupt files account for guest pages and reject address wrap" {
    var files: Files = .{ .handle = 9, .base = .fromInt(0x40000000), .size = 0x10000, .guest_bits = 2, .identities = 255 };
    try t.expectEqual(0x4000c000, files.page(3).?.value);
    try t.expect(files.page(4) == null);
    files.handle = 0xffffffff;
    try t.expect(files.page(0) == null);
    files.handle = 9;
    files.guest_bits = 0;
    try t.expectEqual(0x40003000, files.page(3).?.value);
    files.identities = 65;
    try t.expect(files.page(0) == null);
    files.identities = 2047;
    files.base = .fromInt(0xfffffffffffff000);
    try t.expect(files.page(0) == null);
    try t.expect(hasSupervisorAia("i\x00ssaia\x00sstc\x00", null));
    try t.expect(hasSupervisorAia(null, "rv64imac_ssaia_sstc\x00"));
    try t.expect(!hasSupervisorAia(null, "rv64imac_smaia_xssaia"));
    try t.expect(!hasSupervisorAia("i\x00smaia\x00", "rv64i_ssaia"));
}

/// A device writes the event number or, by default, its interrupt identity.
/// The boot CPU retains this address inside the PCI transport.
pub const Message = struct {
    address: addr.PhysAddr,
    id: u32,
    event: ?u32 = null,
};

/// A translating domain installs an event before the endpoint goes live.
/// Only the BSP can change the mapping during driver attachment.
pub const Translator = struct {
    ctx: *anyopaque,
    map: *const fn (*anyopaque, u16, u32) bool,
    unmap: *const fn (*anyopaque, u16) void,
};

/// Single-owner boot allocator. Each attached device consumes one identity.
pub const Messages = struct {
    address: ?addr.PhysAddr = null,
    next: u32 = 0,
    limit: u32 = 0,
    data_offset: u8 = 0,
    translator: ?Translator = null,
    pending: ?u16 = null,

    /// Accept only the supervisor domain actually selected for this host.
    pub fn init(files: Files, parent: u32, index: u16, wired: u16) Messages {
        if (files.handle != parent or wired == 0 or wired >= files.identities) return .{};
        return .{
            .address = files.page(index) orelse return .{},
            .next = @as(u32, wired) + 1,
            .limit = files.identities,
        };
    }

    /// Offer the same address and identity until the endpoint is live.
    pub fn offer(self: Messages) ?Message {
        if (self.next > self.limit) return null;
        return .{ .address = self.address orelse return null, .id = self.next };
    }

    /// Reserve event zero only when the target domain performs translation.
    pub fn reserve(self: *Messages, requester: u16) ?Message {
        std.debug.assert(self.pending == null);
        var msg = self.offer() orelse return null;
        if (self.data_offset != 0) msg.event = self.data_offset + msg.id;
        if (self.translator) |translator| {
            if (!translator.map(translator.ctx, requester, msg.id)) return null;
            self.pending = requester;
            msg.event = 0;
        }
        return msg;
    }

    /// Drop any provisional translation before reusing the same identity.
    pub fn cancel(self: *Messages) void {
        const requester = self.pending orelse return;
        const translator = self.translator.?;
        translator.unmap(translator.ctx, requester);
        self.pending = null;
    }

    /// Polling, INTx and rejected probes keep the offered identity free.
    pub fn commit(self: *Messages, active: u32) void {
        if (self.offer()) |item| {
            if (item.id == active) {
                self.next += 1;
                self.pending = null;
            }
        }
    }
};

test "translated messages roll back failed probes and commit only live events" {
    const Recorder = struct {
        bound: ?u16 = null,
        fn map(ctx: *anyopaque, requester: u16, id: u32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (requester == 0 or self.bound != null or id != 8192) return false;
            self.bound = requester;
            return true;
        }
        fn unmap(ctx: *anyopaque, requester: u16) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.bound == requester);
            self.bound = null;
        }
    };
    var record: Recorder = .{};
    var pool: Messages = .{
        .address = .fromInt(0x1010040),
        .next = 8192,
        .limit = 8192,
        .translator = .{ .ctx = &record, .map = Recorder.map, .unmap = Recorder.unmap },
    };
    try t.expect(pool.reserve(0) == null);
    try t.expectEqual(0, pool.reserve(0x100).?.event.?);
    pool.commit(36);
    pool.cancel();
    try t.expect(record.bound == null);
    const active = pool.reserve(0x300).?;
    try t.expectEqual(8192, active.id);
    pool.commit(active.id);
    pool.cancel();
    try t.expectEqual(0x300, record.bound.?);
    try t.expect(pool.reserve(0x400) == null);
}

test "PCI messages use the matching supervisor file after the last wired identity" {
    const files = Files{ .handle = 10, .base = .fromInt(0x28000000), .size = 0x10000, .guest_bits = 2, .identities = 127 };
    try t.expect(Messages.init(files, 11, 3, 96).offer() == null);
    try t.expect(Messages.init(files, 10, 4, 96).offer() == null);
    try t.expect(Messages.init(files, 10, 3, 127).offer() == null);
    var pool = Messages.init(files, 10, 3, 96);
    pool.commit(33);
    for (97..128) |id| {
        const dest = pool.offer().?;
        try t.expectEqual(id, dest.id);
        try t.expectEqual(0x2800c000, dest.address.value);
        pool.commit(dest.id);
    }
    try t.expect(pool.offer() == null);
}
