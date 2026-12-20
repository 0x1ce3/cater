//! Userspace IPv4 text conversion for the Cater native ABI.
//! All formatting uses caller-owned memory. No allocation or shared state.

const std = @import("std");

/// Parses exactly four unsigned decimal octets in network order.
pub fn parse(text: []const u8) ?u32 {
    var it = std.mem.splitScalar(u8, text, '.');
    var ip: u32 = 0;
    for (0..4) |_| {
        const part = it.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        var value: u32 = 0;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return null;
            value = value * 10 + (c - '0');
        }
        if (value > 255) return null;
        ip = (ip << 8) | value;
    }
    return if (it.next() == null) ip else null;
}

/// Prints a numeric IPv4 address in dotted decimal.
pub fn format(ip: u32, buf: *[15]u8) []const u8 {
    return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{
        ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255,
    }) catch unreachable;
}

test "dotted decimal address parsing and formatting" {
    var buf: [15]u8 = undefined;
    try std.testing.expectEqual(0x0a000202, parse("10.0.2.2").?);
    try std.testing.expectEqualStrings("10.0.2.15", format(0x0a00020f, &buf));
    try std.testing.expectEqualStrings("255.255.255.255", format(0xffffffff, &buf));
    for ([_][]const u8{ "", "0", "1.2.3", "1.2..4", "256.1.1.1", "1.2.3.4.", "1.2.3.-4", "1.2.3.4.5", "1.2.3.0x1", "x.2.3.4" }) |bad| {
        try std.testing.expect(parse(bad) == null);
    }
}
