//! Userspace PCI identifiers. Only the kernel's immutable boot snapshot
//! is visible. Parsing performs no device access and borrows no storage.

const std = @import("std");
const abi = @import("cater_abi");

/// An exact bus, slot and function in the boot PCI domain.
pub const Location = struct {
    bus: u8,
    slot: u5,
    function: u3,

    /// Parse the canonical hexadecimal bb:ss.f name printed by lspci.
    pub fn parse(text: []const u8) ?Location {
        if (text.len != 7 or text[2] != ':' or text[5] != '.') return null;
        for ([_]usize{ 0, 1, 3, 4, 6 }) |i| {
            if (!std.ascii.isHex(text[i])) return null;
        }
        return .{
            .bus = std.fmt.parseInt(u8, text[0..2], 16) catch return null,
            .slot = std.fmt.parseInt(u5, text[3..5], 16) catch return null,
            .function = std.fmt.parseInt(u3, text[6..7], 16) catch return null,
        };
    }

    /// Test an inventory entry without a second syscall.
    pub fn matches(self: Location, entry: abi.native.PciInfo) bool {
        return self.bus == entry.bus and self.slot == entry.slot and self.function == entry.function;
    }
};

test "PCI selectors cover the last bus, slot and function without truncation" {
    const t = std.testing;
    const last = Location.parse("fF:1f.7").?;
    try t.expectEqual(255, last.bus);
    try t.expectEqual(31, last.slot);
    try t.expectEqual(7, last.function);
    var entry: abi.native.PciInfo = std.mem.zeroes(abi.native.PciInfo);
    try t.expect(Location.parse("00:00.0").?.matches(entry));
    entry.slot = 3;
    try t.expect(!Location.parse("00:00.0").?.matches(entry));
    for ([_][]const u8{ "", "00:00", "0:00.0", "00:20.0", "00:00.8", "00.00.0", "-0:00.0", "00:0_.0", "00:00.0x", "00:00.a" }) |bad| {
        try t.expect(Location.parse(bad) == null);
    }
}
