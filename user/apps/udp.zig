//! Userspace UDP request client. A private connected socket filters peers.
//! One send and one receive preserve packet boundaries, including empty replies.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: udp [--info] [--ttl 1-255] [--tos 0-255] <host> <port> <message> [timeout-ms]\n", .{});
    return 2;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("udp: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Writes the raw reply to stdout so redirection preserves binary data.
pub fn main(argv: []const [:0]const u8) u8 {
    var detailed = false;
    var options = cater.udp.SendOptions{};
    var args = argv;
    while (args.len > 1 and std.mem.startsWith(u8, args[1], "--")) {
        if (std.mem.eql(u8, args[1], "--info")) {
            detailed = true;
            args = args[1..];
        } else {
            if (args.len < 3) return usage();
            const value = std.fmt.parseInt(u8, args[2], 10) catch return usage();
            if (std.mem.eql(u8, args[1], "--ttl") and value != 0) {
                options.ttl = value;
            } else if (std.mem.eql(u8, args[1], "--tos")) {
                options.tos = value;
            } else return usage();
            args = args[2..];
        }
    }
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
    if (detailed) {
        const enabled = cater.udp.enableInfo(fd);
        if (enabled < 0) return fail("metadata", enabled);
    }
    const sent = cater.udp.send(fd, null, args[3], options, 0);
    if (sent != args[3].len) return fail("send", sent);
    var bytes: [cater.abi.native.udp_max_payload]u8 = undefined;
    var info = cater.udp.Info{};
    const n = if (detailed) cater.udp.receive(fd, &bytes, &info, 0) else api.read(fd, &bytes);
    if (n == p.negErrno(.EAGAIN)) {
        cater.io.eprint("udp: no reply within {d} ms\n", .{wait});
        return 1;
    }
    if (n < 0) return fail("receive", n);
    if (detailed) {
        const destination = info.destination orelse return fail("destination", p.negErrno(.EIO));
        const packet = info.packet orelse return fail("interface", p.negErrno(.EIO));
        const stamp = info.timestamp orelse return fail("timestamp", p.negErrno(.EIO));
        var addr: [15]u8 = undefined;
        cater.io.eprint("udp: dst={s}:{d} ifindex={d} ttl={d} tos={d} arrival={d}.{d:0>9} drops={d}\n", .{
            cater.ipv4.format(destination.addressValue(), &addr), destination.portValue(), packet.ipi_ifindex,
            info.ttl orelse 0,                                    info.tos orelse 0,       stamp.tv_sec,
            @as(u64, @intCast(stamp.tv_nsec)),                    info.overflows,
        });
    }
    cater.io.writeAll(1, bytes[0..@intCast(n)]);
    return 0;
}
