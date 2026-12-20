//! Userspace IPv4 datagram echo service. The foreground loop owns its socket
//! and retains the source address and payload until each reply is submitted.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: udpechod [port [packets]]\n", .{});
    return 2;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("udpechod: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Echo complete packets to their senders, optionally exiting after a fixed count.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len > 3) return usage();
    const port = if (args.len > 1) std.fmt.parseInt(u16, args[1], 10) catch return usage() else 2223;
    const limit = if (args.len > 2) std.fmt.parseInt(u32, args[2], 10) catch return usage() else 0;
    if (port == 0 or (args.len > 2 and limit == 0)) return usage();
    const rc = api.socket(p.AF_INET, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return fail("socket", rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    const bound = api.bind(fd, &p.SockAddrIn.init(0, port));
    if (bound < 0) return fail("bind", bound);
    const timeout = api.setReceiveTimeout(fd, 0);
    if (timeout < 0) return fail("timeout", timeout);
    cater.io.print("udpechod: listening on 0.0.0.0:{d}\n", .{port});
    var remaining = limit;
    while (true) {
        var source: p.SockAddrIn = undefined;
        var payload: [cater.abi.native.udp_max_payload]u8 = undefined;
        var vectors = [_]p.IoVec{p.IoVec.output(&payload)};
        var msg = p.MsgHdr.init(&vectors);
        msg.msg_name = @intFromPtr(&source);
        msg.msg_namelen = @sizeOf(p.SockAddrIn);
        const n = api.recvmsg(fd, &msg, 0);
        if (n < 0 or msg.msg_flags != 0) return fail("receive", n);
        vectors[0].iov_len = @intCast(n);
        const sent = api.sendmsg(fd, &msg, 0);
        if (sent != n) return fail("send", sent);
        if (limit != 0) {
            remaining -= 1;
            if (remaining == 0) return 0;
        }
    }
}
