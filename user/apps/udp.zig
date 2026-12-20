//! Userspace UDP request client. A private connected socket filters peers.
//! One write and one receive preserve packet boundaries, including empty replies.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: udp <host> <port> <message> [timeout-ms]\n", .{});
    return 2;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("udp: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Writes the raw reply to stdout so redirection preserves binary data.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len < 4 or args.len > 5) return usage();
    const port = std.fmt.parseInt(u16, args[2], 10) catch return usage();
    const wait = if (args.len == 5) std.fmt.parseInt(u32, args[4], 10) catch return usage() else 2000;
    if (port == 0 or wait == 0 or args[3].len > cater.abi.native.udp_max_payload) return usage();
    const ip = cater.ipv4.parse(args[1]) orelse cater.native.resolve(args[1]) catch |err| {
        cater.io.eprint("udp: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    const rc = api.socket(p.AF_INET, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return fail("socket", rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    const connected = api.connect(fd, &p.SockAddrIn.init(ip, port));
    if (connected < 0) return fail("connect", connected);
    const timeout = api.setReceiveTimeout(fd, @as(u64, wait) * 1000);
    if (timeout < 0) return fail("timeout", timeout);
    const sent = api.write(fd, args[3]);
    if (sent != args[3].len) return fail("send", sent);
    var bytes: [cater.abi.native.udp_max_payload]u8 = undefined;
    const n = api.read(fd, &bytes);
    if (n == p.negErrno(.EAGAIN)) {
        cater.io.eprint("udp: no reply within {d} ms\n", .{wait});
        return 1;
    }
    if (n < 0) return fail("receive", n);
    cater.io.writeAll(1, bytes[0..@intCast(n)]);
    return 0;
}
