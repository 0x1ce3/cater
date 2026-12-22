//! Host QEMU interrupt topology selection. Build steps and the runner
//! share the allowed modes. Guest detection always comes from the FDT.

const std = @import("std");

/// Keep the PLIC default compatible with older QEMU installations.
pub const Mode = enum {
    plic,
    aplic,
    imsic,
    gicv3,

    /// Build a complete machine argument without accepting arbitrary options.
    pub fn machine(self: Mode, allocator: std.mem.Allocator, guests: u8) ![]const u8 {
        if (guests > 7 or (guests != 0 and self != .imsic)) return error.InvalidGuestCount;
        return switch (self) {
            .gicv3 => "virt,acpi=off,gic-version=3",
            .plic => "virt,acpi=off",
            .aplic => "virt,acpi=off,aia=aplic",
            .imsic => try std.fmt.allocPrint(allocator, "virt,acpi=off,aia=aplic-imsic,aia-guests={d}", .{guests}),
        };
    }

    /// Match whole controller names so a direct test cannot pass in MSI mode.
    pub fn marker(self: Mode) []const u8 {
        return switch (self) {
            .gicv3 => "IRQ controller GICv3 ",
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
        return self.controller == .imsic and self.msix;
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
    for ([_]Mode{ .plic, .aplic, .imsic }) |controller| {
        var config: Options = .{ .controller = controller };
        try std.testing.expectEqual(8, config.assignedBars(true));
        try std.testing.expectEqual(6, config.assignedBars(false));
        try std.testing.expectEqual(controller == .imsic, config.directMessages());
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

fn checkCounters(log: []const u8) !void {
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
            if (!wired or id != 33) return error.ExpectedSharedPin;
        } else if (wired or id <= 96 or id > 255) return error.ExpectedDirectMessage;
        try devices[slot].record(id, claims);
    }
    for (devices) |device| {
        if (device.after == null or device.after.? <= device.before.?) return error.MissingDelivery;
    }
    if (devices[1].id == devices[2].id) return error.SharedMessage;
}

/// Require working traffic on all four networks plus matching observations
/// from PCI, the IRQ API and procfs. The root and bridged pins share IRQ 33.
pub fn verifyMixed(log: []const u8, rng: bool) !void {
    if (std.mem.count(u8, log, "  INTx IRQ 33 (no MSI-X capability)") != 2 or
        std.mem.count(u8, log, "  MSI-X IRQ ") != (if (rng) @as(usize, 3) else 2) or
        std.mem.count(u8, log, "queue 0 vector 0 of 1 ") != 1 or
        std.mem.count(u8, log, "MSI-X  eth2") != 1 or
        std.mem.count(u8, log, "MSI-X  eth3") != 1 or
        std.mem.count(u8, log, "APLIC-IMSIC  eth0,eth1") != 1)
        return error.InterruptReportMissing;
    for ([_][]const u8{ "10.0.2.2", "10.42.0.2", "10.43.0.2", "10.44.0.2" }) |gateway| {
        var buf: [48]u8 = undefined;
        const reply = try std.fmt.bufPrint(&buf, "Reply from {s} ", .{gateway});
        if (std.mem.count(u8, log, reply) != 1) return error.MissingGateway;
    }
    try checkCounters(log);
}

test "mixed delivery requires stable distinct identities and a count increase on every source" {
    const head = "33 0 3 3 wired 5 0 eth0,eth1\r\n98 0 3 3 MSI-X 4 0 eth2\n99 0 3 3 MSI-X 5 0 eth3\n";
    const tail = "33 0 3 3 wired 9 0 eth0,eth1\n98 0 3 3 MSI-X 6 0 eth2\n";
    try checkCounters(head ++ tail ++ "99 0 3 3 MSI-X 7 0 eth3\n");
    try std.testing.expectError(error.MissingDelivery, checkCounters(head ++ tail));
    try std.testing.expectError(error.MissingDelivery, checkCounters(head ++ tail ++ "99 0 3 3 MSI-X 5 0 eth3\n"));
    try std.testing.expectError(error.UnstableRoute, checkCounters(head ++ tail ++ "100 0 3 3 MSI-X 7 0 eth3\n"));
    try std.testing.expectError(error.ExpectedDirectMessage, checkCounters("34 0 3 3 wired 5 0 eth2\n"));
    try std.testing.expectError(error.ExpectedSharedPin, checkCounters("32 0 3 3 wired 5 0 eth0,eth1\n"));
}
