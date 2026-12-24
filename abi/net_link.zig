//! Layer 0 network interface names, indexes and Linux request layouts.
//! Index zero means automatic selection. Names are static and allocation
//! free. Validate presence against a live link inventory separately.

const std = @import("std");

/// Maximum number of Ethernet adapters discovered at boot.
pub const capacity = 4;
/// Packet-info index of the first Ethernet device.
pub const ethernet = 1;
/// Packet-info index reserved for local delivery, even on a system with no NIC.
pub const loopback = 2;
/// Linux IFNAMSIZ, including room for the terminating zero.
pub const name_size = 16;

const names = [_][]const u8{ "eth0", "lo", "eth1", "eth2", "eth3" };

/// Convert a zero-based hardware slot to a stable packet-info index.
pub fn indexForSlot(slot: usize) u32 {
    std.debug.assert(slot < capacity);
    return if (slot == 0) ethernet else @intCast(slot + 2);
}

/// Return a hardware slot only for a supported Ethernet index.
pub fn slotForIndex(index: u32) ?usize {
    if (index == ethernet) return 0;
    if (index <= loopback or index > capacity + 1) return null;
    return index - 2;
}

/// Canonical short name for one supported index.
pub fn name(index: u32) ?[]const u8 {
    if (index == 0 or index > names.len) return null;
    return names[index - 1];
}

/// Resolve a literal name without assuming a device is attached.
pub fn lookup(text: []const u8) ?u32 {
    for (names, 1..) |item, index| if (std.mem.eql(u8, text, item)) return @intCast(index);
    return null;
}

/// Linux ifreq. Only the field selected by the ioctl has a meaning.
pub const Request = extern struct {
    ifname: [name_size]u8 = @splat(0),
    data: [24]u8 align(8) = @splat(0),

    /// Zero all padding and copy a single canonical name.
    pub fn init(id: u32) ?Request {
        const text = name(id) orelse return null;
        var result: Request = .{};
        @memcpy(result.ifname[0..text.len], text);
        return result;
    }

    /// Ignore unused storage after the first NUL.
    pub fn index(self: *const Request) ?u32 {
        return lookup(std.mem.sliceTo(&self.ifname, 0));
    }
};

/// Linux ifconf. A null destination asks for the required byte count.
pub const List = extern struct {
    len: i32 = 0,
    pad: u32 = 0,
    records: u64 = 0,
};

test "interface names keep existing indexes when links are added" {
    const t = std.testing;
    try t.expectEqual(capacity + 1, names.len);
    try t.expectEqualStrings("lo", name(loopback).?);
    try t.expectEqualStrings("eth0", name(ethernet).?);
    try t.expect(slotForIndex(0) == null and slotForIndex(loopback) == null and slotForIndex(6) == null);
    for (0..capacity) |slot| {
        const id = indexForSlot(slot);
        try t.expectEqual(slot, slotForIndex(id).?);
        var req = Request.init(id).?;
        req.ifname[15] = 0xaa;
        try t.expectEqual(id, req.index().?);
    }
    for ([_][]const u8{ "", "lo0", "eth", "ETH0", "eth01", "eth4", "eth1\x00" }) |bad|
        try t.expect(lookup(bad) == null);
    try t.expect(name(0) == null and name(6) == null);
    try t.expectEqual(40, @sizeOf(Request));
    try t.expectEqual(16, @offsetOf(Request, "data"));
    try t.expectEqual(16, @sizeOf(List));
    try t.expectEqual(8, @offsetOf(List, "records"));
}
