//! Userspace UDP datagram echo service. The foreground loop owns its socket
//! and retains the source address and payload until each reply is submitted.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: udpechod [-6] [-I interface] [port [packets]]\n", .{});
    return 2;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("udpechod: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Echo complete packets to their senders, optionally exiting after a fixed count.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    const v6 = opts.v6;
    const args = opts.args;
    if (args.len > 2) return usage();
    const port = if (args.len > 0) std.fmt.parseInt(u16, args[0], 10) catch return usage() else 2223;
    const limit = if (args.len > 1) std.fmt.parseInt(u32, args[1], 10) catch return usage() else 0;
    if (port == 0 or (args.len > 1 and limit == 0)) return usage();
    const local = cater.Endpoint.wildcard(v6, port);
    const rc = api.socket(local.family(), p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return fail("socket", rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    if (opts.index != 0) {
        const selected = api.bindInterface(fd, opts.index);
        if (selected < 0) return fail("interface", selected);
    }
    const bound = local.bind(fd);
    if (bound < 0) return fail("bind", bound);
    const timeout = api.setReceiveTimeout(fd, 0);
    if (timeout < 0) return fail("timeout", timeout);
    const Datagram = @import("echo_loop.zig").Datagram;
    var packet: Datagram = .{};
    const prepared = packet.prepare(fd, v6);
    if (prepared < 0) return fail("packet info", prepared);
    cater.io.print("udpechod: listening on {s}:{d}\n", .{ if (v6) "[::]" else "0.0.0.0", port });
    while (limit == 0 or packet.replies < limit) {
        const result = packet.service(fd);
        if (result < 0) return fail("echo", result);
    }
    return 0;
}
