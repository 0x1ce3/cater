//! Userspace HTTP/1.0 client for plain IPv4 TCP. One handle owns the stream.
//! Only the request and a bounded response chunk live on the caller's stack.

const std = @import("std");
const cater = @import("cater");
const api = cater.native;
const mem = std.mem;

const Url = struct {
    authority: []const u8,
    host: []const u8,
    port: u16,
    path: []const u8,

    fn parse(arg: []const u8) ?Url {
        const text = if (mem.startsWith(u8, arg, "http://")) arg[7..] else arg;
        for (text) |ch| if (ch <= ' ' or ch >= 127 or ch == '#') return null;
        const end = mem.indexOfScalar(u8, text, '/') orelse text.len;
        const authority = text[0..end];
        var parts = mem.splitScalar(u8, authority, ':');
        const host = parts.first();
        if (host.len == 0 or host.len > 254) return null;
        for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.') return null;
        var port: u16 = 80;
        if (parts.next()) |value| {
            if (parts.next() != null) return null;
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

/// Prints the complete response, including status line and headers, to stdout.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 2) return usage();
    const url = Url.parse(args[1]) orelse return usage();
    var buf: [1024]u8 = undefined;
    const request = std.fmt.bufPrint(&buf, "GET {s} HTTP/1.0\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ url.path, url.authority }) catch return usage();
    const ip = cater.ipv4.parse(url.host) orelse api.resolve(url.host) catch |err| {
        cater.io.eprint("httpget: {s}: {s}\n", .{ url.host, @errorName(err) });
        return 1;
    };
    const rc = api.tcpConnect(ip, url.port);
    if (rc < 0) return failure(rc);
    const handle: u32 = @intCast(rc);
    defer _ = api.handleClose(handle);
    const sent = api.tcpWriteAll(handle, request);
    if (sent < 0) return failure(sent);
    var received = false;
    while (true) {
        const n = api.tcpRead(handle, &buf);
        if (n < 0) return failure(n);
        if (n == 0) break;
        received = true;
        const chunk = buf[0..@intCast(n)];
        var written: usize = 0;
        while (written < chunk.len) {
            const amount = cater.posix.write(1, chunk[written..]);
            if (amount <= 0) {
                cater.io.eprint("httpget: output write failed ({d})\n", .{amount});
                return 1;
            }
            written += @intCast(amount);
        }
    }
    const closed = api.tcpShutdown(handle);
    if (closed < 0) return failure(closed);
    if (!received) {
        cater.io.eprint("httpget: empty response\n", .{});
        return 1;
    }
    return 0;
}

fn usage() u8 {
    cater.io.eprint("usage: httpget http://host[:port][/path]\n", .{});
    return 2;
}

fn failure(rc: i64) u8 {
    const neg = cater.abi.posix.negErrno;
    const msg: []const u8 = switch (rc) {
        neg(.ECONNREFUSED) => "connection refused",
        neg(.ECONNRESET) => "connection reset",
        neg(.ETIMEDOUT) => "request timed out",
        neg(.EBUSY) => "TCP client busy",
        neg(.EAGAIN) => "waiting for DHCP",
        neg(.ENODEV) => "no network device",
        neg(.EINVAL) => "invalid destination",
        else => "network error",
    };
    cater.io.eprint("httpget: {s} ({d})\n", .{ msg, rc });
    return 1;
}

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
