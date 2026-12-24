//! Userspace IPv6 literals and interface zones. Parsing and formatting
//! use bounded caller-owned memory and never consult DNS or global state.
const std = @import("std");
const abi = @import("cater_abi");
const Address = abi.ipv6.Address;
const ipv4 = @import("ipv4.zig");

/// Numeric address and optional interface index from a scoped literal.
pub const Scoped = struct {
    address: Address,
    scope: u32 = 0,
};

/// Resolve a local zone name or explicit positive index.
pub fn zone(text: []const u8) ?u32 {
    if (abi.net_link.lookup(text)) |id| return id;
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const index = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (index == 0) null else index;
}

/// Parse an address with a zone such as fe80::1%eth0.
pub fn parseScoped(text: []const u8) ?Scoped {
    const at = std.mem.indexOfScalar(u8, text, '%') orelse return .{ .address = parse(text) orelse return null };
    const address = parse(text[0..at]) orelse return null;
    if (!address.scoped()) return null;
    return .{ .address = address, .scope = zone(text[at + 1 ..]) orelse return null };
}

fn words(text: []const u8, out: *[8]u16, final: bool) ?usize {
    if (text.len == 0) return 0;
    var it = std.mem.splitScalar(u8, text, ':');
    var n: usize = 0;
    while (it.next()) |part| {
        if (n == 8 or part.len == 0) return null;
        if (std.mem.indexOfScalar(u8, part, '.') != null) {
            if (!final or n > 6 or it.next() != null) return null;
            var octets = std.mem.splitScalar(u8, part, '.');
            while (octets.next()) |octet| if (octet.len > 1 and octet[0] == '0') return null;
            const addr = ipv4.parse(part) orelse return null;
            out[n] = @intCast(addr >> 16);
            out[n + 1] = @truncate(addr);
            return n + 2;
        }
        if (part.len > 4) return null;
        var word: u16 = 0;
        for (part) |digit| {
            const value = std.fmt.charToDigit(digit, 16) catch return null;
            word = (word << 4) | value;
        }
        out[n] = word;
        n += 1;
    }
    return n;
}

/// Accept exactly eight hexadecimal words, a single zero-run abbreviation
/// or a final dotted decimal pair of words. Brackets belong to URI syntax.
pub fn parse(text: []const u8) ?Address {
    if (text.len < 2 or text.len > 45) return null;
    var pieces: [8]u16 = @splat(0);
    if (std.mem.indexOf(u8, text, "::")) |at| {
        const left = words(text[0..at], &pieces, false) orelse return null;
        var tail: [8]u16 = undefined;
        const right = words(text[at + 2 ..], &tail, true) orelse return null;
        if (left + right >= 8) return null;
        @memcpy(pieces[8 - right ..], tail[0..right]);
    } else if ((words(text, &pieces, true) orelse return null) != 8) return null;
    return .fromWords(pieces);
}

/// Print lowercase hexadecimal with the first longest run compressed.
/// IPv4-mapped addresses use a dotted decimal suffix.
pub fn format(address: Address, buffer: *[39]u8) []const u8 {
    if (address.mapped()) |mapped| {
        var tmp: [15]u8 = undefined;
        return std.fmt.bufPrint(buffer, "::ffff:{s}", .{ipv4.format(mapped, &tmp)}) catch unreachable;
    }
    var pieces: [8]u16 = undefined;
    var start: usize = 8;
    var longest: usize = 1;
    var zeros: usize = 0;
    for (&pieces, 0..) |*word, i| {
        word.* = std.mem.readInt(u16, address.bytes[2 * i ..][0..2], .big);
        zeros = if (word.* == 0) zeros + 1 else 0;
        if (zeros > longest) {
            longest = zeros;
            start = i + 1 - zeros;
        }
    }
    var n: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (i == start) {
            @memcpy(buffer[n..][0..2], "::");
            n += 2;
            i += longest;
        } else {
            if (n > 0 and buffer[n - 1] != ':') {
                buffer[n] = ':';
                n += 1;
            }
            const part = std.fmt.bufPrint(buffer[n..], "{x}", .{pieces[i]}) catch unreachable;
            n += part.len;
            i += 1;
        }
    }
    return buffer[0..n];
}

test "canonical IPv6 literals, compression ties, mixed syntax and zones" {
    const t = std.testing;
    var buf: [39]u8 = undefined;
    for ([_][2][]const u8{
        .{ "::", "::" },
        .{ "0:0:0:0:0:0:0:1", "::1" },
        .{ "1:02:003:4:5:0:6:7", "1:2:3:4:5:0:6:7" },
        .{ "2001:DB8:0:0:A:0:0:1", "2001:db8::a:0:0:1" },
        .{ "2001:db8::", "2001:db8::" },
        .{ "::FFFF:c000:201", "::ffff:192.0.2.1" },
        .{ "::192.0.2.1", "::c000:201" },
        .{ "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff" },
    }) |entry| {
        const address = parse(entry[0]).?;
        const rendered = format(address, &buf);
        try t.expectEqualStrings(entry[1], rendered);
        try t.expect(address.eql(parse(rendered).?));
    }
    try t.expectEqual(1, parseScoped("fe80::1%eth0").?.scope);
    try t.expectEqual(2, parseScoped("ff02::1%lo").?.scope);
    try t.expectEqual(3, parseScoped("fe80::ab%eth1").?.scope);
    try t.expectEqual(5, parseScoped("ff02::2%eth3").?.scope);
    try t.expect(parseScoped("fe80::1%eth4") == null);
    try t.expectEqual(20, parseScoped("fe80::1%20").?.scope);
}

test "reject broken IPv6 delimiters, overfull addresses and ambiguous zones" {
    for ([_][]const u8{
        "",              ":",                  ":::",              "1:",               "1::2::3",   ":::+1",       "-1::",         "0x1::", "1_0::",    "G::",       "fffff::",
        "1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9",  "1:2:3:4:5:6:7::8", "::ffff:1.2.3.256", "1.2.3.4::", "::1.2.3.4:5", "::192.0.02.1", "[::1]", "fe80::1%", "fe80::1%0", "fe80::1%lo%1",
        "::1%eth0",      "fe80::1%4294967296",
    }) |invalid| try std.testing.expect(parseScoped(invalid) == null);
}
