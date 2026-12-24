//! Userspace HTTP/1.0 client for IPv4 and IPv6. A close-on-exec socket owns the stream.
//! Only the request and a bounded response chunk live on the caller's stack.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

/// Prints the complete response, including status line and headers, to stdout.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    if (opts.args.len != 1) return usage();
    const url = cater.http.Url.parse(opts.args[0]) orelse return usage();
    var buf: [1024]u8 = undefined;
    const request = std.fmt.bufPrint(&buf, "GET {s} HTTP/1.0\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ url.path, url.authority }) catch return usage();
    const peer = cater.native.resolveEndpointOn(url.host, url.port, opts.v6, opts.index) catch |err| {
        cater.io.eprint("httpget: {s}: {s}\n", .{ url.host, @errorName(err) });
        return 1;
    };
    const rc = api.socket(peer.family(), posix.SOCK_STREAM | posix.SOCK_CLOEXEC, posix.IPPROTO_TCP);
    if (rc < 0) return failure(rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    if (opts.index != 0) {
        const result = api.bindInterface(fd, opts.index);
        if (result < 0) return failure(result);
    }
    const connected = peer.connect(fd);
    if (connected < 0) return failure(connected);
    const sent = writeAll(fd, request);
    if (sent < 0) return failure(sent);
    var received = false;
    while (true) {
        const n = api.read(fd, &buf);
        if (n == posix.negErrno(.EAGAIN)) return failure(posix.negErrno(.ETIMEDOUT));
        if (n < 0) return failure(n);
        if (n == 0) break;
        received = true;
        const written = writeAll(1, buf[0..@intCast(n)]);
        if (written < 0) {
            cater.io.eprint("httpget: output write failed ({d})\n", .{written});
            return 1;
        }
    }
    const closed = api.shutdown(fd, posix.SHUT_WR);
    if (closed < 0) return failure(closed);
    if (!received) {
        cater.io.eprint("httpget: empty response\n", .{});
        return 1;
    }
    return 0;
}

fn writeAll(fd: i32, bytes: []const u8) i64 {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = api.write(fd, bytes[offset..]);
        if (n <= 0) return if (n == 0) posix.negErrno(.EPIPE) else n;
        offset += @intCast(n);
    }
    return @intCast(offset);
}

fn usage() u8 {
    cater.io.eprint("usage: httpget [-6] [-I interface] http://host[:port][/path] (use brackets for IPv6 literals)\n", .{});
    return 2;
}

fn failure(rc: i64) u8 {
    const neg = cater.abi.posix.negErrno;
    const msg: []const u8 = switch (rc) {
        neg(.ECONNREFUSED) => "connection refused",
        neg(.ECONNRESET) => "connection reset",
        neg(.ETIMEDOUT) => "request timed out",
        neg(.EBUSY) => "TCP client busy",
        neg(.ENOBUFS) => "TCP connection table full",
        neg(.EAGAIN) => "waiting for DHCP",
        neg(.ENODEV) => "no network device",
        neg(.EINVAL) => "invalid destination",
        else => "network error",
    };
    cater.io.eprint("httpget: {s} ({d})\n", .{ msg, rc });
    return 1;
}
