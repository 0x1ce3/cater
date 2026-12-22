//! Host QEMU interrupt topology selection. Build steps and the runner
//! share the allowed modes. Guest detection uses the firmware handoff.

const std = @import("std");

/// Keep the PLIC default compatible with older QEMU installations.
pub const Mode = enum {
    plic,
    aplic,
    imsic,
    gicv3,
    ioapic,

    /// Build a complete machine argument without accepting arbitrary options.
    pub fn machine(self: Mode, allocator: std.mem.Allocator, guests: u8) ![]const u8 {
        if (guests > 7 or (guests != 0 and self != .imsic)) return error.InvalidGuestCount;
        return switch (self) {
            .gicv3 => "virt,acpi=off,gic-version=3",
            .ioapic => "q35",
            .plic => "virt,acpi=off",
            .aplic => "virt,acpi=off,aia=aplic",
            .imsic => try std.fmt.allocPrint(allocator, "virt,acpi=off,aia=aplic-imsic,aia-guests={d}", .{guests}),
        };
    }

    /// QEMU routes slot five and the bridged peer to the same input.
    pub fn sharedPin(self: Mode) u32 {
        return switch (self) {
            .gicv3 => 36,
            .ioapic => 21,
            else => 33,
        };
    }

    fn validMessage(self: Mode, id: u32) bool {
        return switch (self) {
            .imsic => id >= 97 and id <= 255,
            .gicv3 => id >= 8192 and id < 8198,
            .ioapic => id >= 32 and id < 38,
            else => false,
        };
    }

    /// Match whole controller names so a direct test cannot pass in MSI mode.
    pub fn marker(self: Mode) []const u8 {
        return switch (self) {
            .gicv3 => "IRQ controller GICv3 ",
            .ioapic => "IRQ controller IOAPIC ",
            .plic => "IRQ controller PLIC ",
            .aplic => "IRQ controller APLIC ",
            .imsic => "IRQ controller APLIC-IMSIC ",
        };
    }
};

test "QEMU interrupt modes validate guest file counts and exact markers" {
    const t = std.testing;
    const allocator = t.allocator;
    try t.expectError(error.InvalidGuestCount, Mode.plic.machine(allocator, 1));
    try t.expectError(error.InvalidGuestCount, Mode.imsic.machine(allocator, 8));
    const machine = try Mode.imsic.machine(allocator, 3);
    defer allocator.free(machine);
    try t.expectEqualStrings("virt,acpi=off,aia=aplic-imsic,aia-guests=3", machine);
    try t.expect(std.mem.indexOf(u8, Mode.imsic.marker(), Mode.aplic.marker()) == null);
}

/// Host-selected topology for every boot, including isolated link peers.
/// Disabling MSI-X here removes the device capability in QEMU itself.
pub const Options = struct {
    controller: Mode = .plic,
    guests: u8 = 0,
    msix: bool = true,

    /// PCI endpoints can bypass the wired controller only with both features.
    pub fn directMessages(self: Options) bool {
        return (self.controller == .imsic or self.controller == .gicv3 or self.controller == .ioapic) and self.msix;
    }

    /// Both disks retain a table BAR. A NIC or entropy device exposing
    /// MSI-X needs its own table BAR beside the modern VirtIO registers.
    pub fn assignedBars(self: Options, rng: bool) u8 {
        const interrupt_devices: u8 = if (rng) 2 else 1;
        const slots: u8 = if (self.msix) 2 else 1;
        return 4 + interrupt_devices * slots;
    }
};

test "PCI vector visibility changes BAR counts independently of the interrupt file" {
    for ([_]Mode{ .plic, .aplic, .imsic, .gicv3, .ioapic }) |controller| {
        var config: Options = .{ .controller = controller };
        try std.testing.expectEqual(8, config.assignedBars(true));
        try std.testing.expectEqual(6, config.assignedBars(false));
        try std.testing.expectEqual(controller == .imsic or controller == .gicv3 or controller == .ioapic, config.directMessages());
        config.msix = false;
        try std.testing.expectEqual(6, config.assignedBars(true));
        try std.testing.expectEqual(5, config.assignedBars(false));
        try std.testing.expect(!config.directMessages());
    }
}

const Samples = struct {
    id: u32 = 0,
    before: ?u64 = null,
    after: ?u64 = null,

    fn record(self: *Samples, id: u32, count: u64) !void {
        if (self.before == null) {
            self.id = id;
            self.before = count;
        } else if (self.id == id and self.after == null) {
            self.after = count;
        } else return error.UnstableRoute;
    }
};

fn checkCounters(mode: Mode, log: []const u8) !void {
    var devices: [3]Samples = @splat(.{});
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const id = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        for (0..3) |_| _ = fields.next() orelse break;
        const path = fields.next() orelse continue;
        if (!std.mem.eql(u8, path, "wired") and !std.mem.eql(u8, path, "MSI-X")) continue;
        const claims = try std.fmt.parseInt(u64, fields.next() orelse return error.MissingCount, 10);
        _ = fields.next() orelse return error.MissingDelta;
        const owners = fields.next() orelse return error.MissingOwner;
        const slot = for ([_][]const u8{ "eth0,eth1", "eth2", "eth3" }, 0..) |name, i| {
            if (std.mem.eql(u8, name, owners)) break i;
        } else continue;
        const wired = std.mem.eql(u8, path, "wired");
        if (slot == 0) {
            if (!wired or id != mode.sharedPin()) return error.ExpectedSharedPin;
        } else if (wired or !mode.validMessage(id)) return error.ExpectedDirectMessage;
        try devices[slot].record(id, claims);
    }
    for (devices) |device| {
        if (device.after == null or device.after.? <= device.before.?) return error.MissingDelivery;
    }
    if (devices[1].id == devices[2].id) return error.SharedMessage;
}

/// Require working traffic on all four networks plus matching observations
/// from PCI, the IRQ API and procfs. The root and bridged pins must share the same input.
pub fn verifyMixed(mode: Mode, log: []const u8, rng: bool) !void {
    var description: [64]u8 = undefined;
    const wire = try std.fmt.bufPrint(&description, "  INTx IRQ {d} (no MSI-X capability)", .{mode.sharedPin()});
    const owners = switch (mode) {
        .gicv3 => "GICv3  eth0,eth1",
        .ioapic => "IOAPIC  eth0,eth1",
        else => "APLIC-IMSIC  eth0,eth1",
    };
    if (std.mem.count(u8, log, wire) != 2 or
        std.mem.count(u8, log, "  MSI-X IRQ ") != (if (rng) @as(usize, 3) else 2) or
        std.mem.count(u8, log, "queue 0 vector 0 of 1 ") != 1 or
        std.mem.count(u8, log, "MSI-X  eth2") != 1 or
        std.mem.count(u8, log, "MSI-X  eth3") != 1 or
        std.mem.count(u8, log, owners) != 1)
        return error.InterruptReportMissing;
    for ([_][]const u8{ "10.0.2.2", "10.42.0.2", "10.43.0.2", "10.44.0.2" }) |gateway| {
        var buf: [48]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buf, "Reply from {s} ", .{gateway});
        if (std.mem.count(u8, log, reply) != 1) return error.MissingGateway;
    }
    try checkCounters(mode, log);
}

test "GICv3 mixed routes require LPIs and a shared platform SPI" {
    const both = "36 0 0 0 wired 3 0 eth0,eth1\n8193 0 0 0 MSI-X 1 0 eth2\n8194 0 0 0 MSI-X 1 0 eth3\n" ++
        "36 0 0 0 wired 7 0 eth0,eth1\n8193 0 0 0 MSI-X 2 0 eth2\n8194 0 0 0 MSI-X 2 0 eth3\n";
    try checkCounters(.gicv3, both);
    try std.testing.expectError(error.ExpectedSharedPin, checkCounters(.imsic, both));
    try std.testing.expectError(error.ExpectedDirectMessage, checkCounters(.gicv3, "98 0 0 0 MSI-X 1 0 eth2\n"));
}

test "mixed delivery requires stable distinct identities and a count increase on every source" {
    const head = "33 0 3 3 wired 5 0 eth0,eth1\r\n98 0 3 3 MSI-X 4 0 eth2\n99 0 3 3 MSI-X 5 0 eth3\n";
    const tail = "33 0 3 3 wired 9 0 eth0,eth1\n98 0 3 3 MSI-X 6 0 eth2\n";
    try checkCounters(.imsic, head ++ tail ++ "99 0 3 3 MSI-X 7 0 eth3\n");
    try std.testing.expectError(error.MissingDelivery, checkCounters(.imsic, head ++ tail));
    try std.testing.expectError(error.MissingDelivery, checkCounters(.imsic, head ++ tail ++ "99 0 3 3 MSI-X 5 0 eth3\n"));
    try std.testing.expectError(error.UnstableRoute, checkCounters(.imsic, head ++ tail ++ "100 0 3 3 MSI-X 7 0 eth3\n"));
    try std.testing.expectError(error.ExpectedDirectMessage, checkCounters(.imsic, "34 0 3 3 wired 5 0 eth2\n"));
    try std.testing.expectError(error.ExpectedSharedPin, checkCounters(.imsic, "32 0 3 3 wired 5 0 eth0,eth1\n"));
}
