//! Userspace HTTP request targets. The parser borrows immutable input
//! and rejects control characters before a request reaches the wire.
const std = @import("std");
const mem = std.mem;

/// Borrowed slices into the command argument. Preserve the authority for Host.
pub const Url = struct {
    authority: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,

    /// Accept a DNS name, IPv4 literal or bracketed IPv6 address.
    pub fn parse(arg: []const u8) ?Url {
        const text = if (mem.startsWith(u8, arg, "http://")) arg[7..] else arg;
        for (text) |ch| if (ch <= ' ' or ch >= 127 or ch == '#') return null;
        const end = mem.indexOfScalar(u8, text, '/') orelse text.len;
        const authority = text[0..end];
        if (authority.len == 0) return null;
        var host: []const u8 = undefined;
        var suffix: []const u8 = undefined;
        if (authority[0] == '[') {
            const close = mem.indexOfScalar(u8, authority, ']') orelse return null;
            host = authority[1..close];
            const ip = @import("ipv6.zig").parse(host) orelse return null;
            if (ip.mapped() != null) return null;
            suffix = authority[close + 1 ..];
        } else {
            const split = mem.indexOfScalar(u8, authority, ':') orelse authority.len;
            host = authority[0..split];
            if (host.len == 0 or host.len > 254) return null;
            for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.') return null;
            suffix = authority[split..];
        }
        var port: u16 = 80;
        if (suffix.len != 0) {
            if (suffix[0] != ':') return null;
            const value = suffix[1..];
            for (value) |ch| if (!std.ascii.isDigit(ch)) return null;
            port = std.fmt.parseInt(u16, value, 10) catch return null;
            if (port == 0) return null;
        }
        return .{
            .authority = authority,
            .host = host,
            .port = port,
            .path = if (end == text.len) "/" else text[end..],
        };
    }
};

test "HTTP authority and path stay within the request line and Host field" {
    const t = std.testing;
    const url = Url.parse("http://10.0.2.2:8080/docs?q=1").?;
    try t.expectEqualStrings("10.0.2.2:8080", url.authority);
    try t.expectEqualStrings("10.0.2.2", url.host);
    try t.expectEqual(8080, url.port);
    try t.expectEqualStrings("/docs?q=1", url.path);
    try t.expectEqualStrings("/", Url.parse("example.com").?.path);
    for ([_][]const u8{ "", "https://a", "http:///x", "x:0", "x:65536", "x:3:4", "x/a\r\nHost:y", "user@host", "x/a b" }) |bad|
        try t.expect(Url.parse(bad) == null);
}

test "HTTP IPv6 brackets belong to Host and do not reach the resolver" {
    const t = std.testing;
    const url = Url.parse("http://[2001:db8::7]:8080/a?b=c").?;
    try t.expectEqualStrings("[2001:db8::7]:8080", url.authority);
    try t.expectEqualStrings("2001:db8::7", url.host);
    try t.expectEqual(8080, url.port);
    try t.expectEqualStrings("/a?b=c", url.path);
    try t.expectEqual(80, Url.parse("[::1]").?.port);
    for ([_][]const u8{ "[]", "[::", "::1", "[::1]x", "[::1]:", "[::1]:0", "[::1]:1:2", "[host]", "[127.0.0.1]", "[::ffff:127.0.0.1]", "[fe80::1%25eth0]", "[::1]@host", "[::1]\r\n" }) |bad|
        try t.expect(Url.parse(bad) == null);
}
