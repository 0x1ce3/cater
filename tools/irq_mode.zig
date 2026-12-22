//! Host QEMU interrupt topology selection. Build steps and the runner
//! share the allowed modes. Guest detection always comes from the FDT.

const std = @import("std");

/// Keep the PLIC default compatible with older QEMU installations.
pub const Mode = enum {
    plic,
    aplic,
    imsic,

    /// Build a complete machine argument without accepting arbitrary options.
    pub fn machine(self: Mode, allocator: std.mem.Allocator, guests: u8) ![]const u8 {
        if (guests > 7 or (guests != 0 and self != .imsic)) return error.InvalidGuestCount;
        return switch (self) {
            .plic => "virt,acpi=off",
            .aplic => "virt,acpi=off,aia=aplic",
            .imsic => try std.fmt.allocPrint(allocator, "virt,acpi=off,aia=aplic-imsic,aia-guests={d}", .{guests}),
        };
    }

    /// Match whole controller names so a direct test cannot pass in MSI mode.
    pub fn marker(self: Mode) []const u8 {
        return switch (self) {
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
