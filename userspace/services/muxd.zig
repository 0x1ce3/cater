//! Foreground userspace TCP and UDP echo service. One nonblocking loop owns
//! the sockets and observes stdin for a graceful shutdown request.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: muxd [-6|--dual] [-I interface] [tcp-port udp-port]\n", .{});
    return 2;
}

fn bind(device: u32, kind: u32, v6: bool, port: u16) i64 {
    const local = cater.Endpoint.wildcard(v6, port);
    const fd = api.socket(local.family(), kind | p.SOCK_NONBLOCK | p.SOCK_CLOEXEC, 0);
    if (fd < 0) return fd;
    const rc = if (device == 0) 0 else api.bindInterface(@intCast(fd), device);
    const result = if (rc < 0) rc else local.bind(@intCast(fd));
    if (result >= 0) return fd;
    _ = api.close(@intCast(fd));
    return result;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("muxd: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Run until stdin supplies q or closes. A pipe can control the service too.
pub fn main(argv: []const [:0]const u8) u8 {
    const leading = argv.len > 1 and std.mem.eql(u8, argv[1], "--dual");
    const opts = cater.LinkOptions.parse(if (leading) argv[2..] else argv[1..]) orelse return usage();
    const v6 = opts.v6;
    const trailing = !leading and opts.args.len > 0 and std.mem.eql(u8, opts.args[0], "--dual");
    const dual = leading or trailing;
    const args = if (trailing) opts.args[1..] else opts.args;
    if ((dual and v6) or (args.len != 0 and args.len != 2)) return usage();
    const tcp_port = if (args.len == 2) std.fmt.parseInt(u16, args[0], 10) catch return usage() else 2222;
    const udp_port = if (args.len == 2) std.fmt.parseInt(u16, args[1], 10) catch return usage() else 2223;
    if (tcp_port == 0 or udp_port == 0) return usage();
    const loop = @import("echo_loop.zig");
    var storage: [2]loop.Service = @splat(.{});
    const services = storage[0..if (dual) @as(usize, 2) else 1];
    defer for (services) |*service| service.deinit();
    for (services, 0..) |*service, i| {
        const ipv6 = v6 or i == 1;
        const udp = bind(opts.index, p.SOCK_DGRAM, ipv6, udp_port);
        if (udp < 0) return fail("bind UDP", udp);
        service.udp = @intCast(udp);
        const prepared = service.packet.prepare(service.udp, ipv6);
        if (prepared < 0) return fail("UDP packet info", prepared);
        const tcp = bind(opts.index, p.SOCK_STREAM, ipv6, tcp_port);
        if (tcp < 0) return fail("bind TCP", tcp);
        service.server = @intCast(tcp);
        const rc = api.listen(service.server, 8);
        if (rc < 0) return fail("listen", rc);
    }
    // Console control stays single-key. Pipe control needs no mode change.
    var saved: p.tty.Termios = undefined;
    const console = api.tcgetattr(0, &saved) == 0;
    if (console) {
        var mode = saved;
        mode.lflag &= ~(p.tty.ICANON | p.tty.ECHO);
        mode.cc[p.tty.VMIN] = 1;
        mode.cc[p.tty.VTIME] = 0;
        const result = api.tcsetattr(0, p.tty.TCSETS, &mode);
        if (result < 0) return fail("terminal", result);
    }
    defer if (console) {
        _ = api.tcsetattr(0, p.tty.TCSETS, &saved);
    };
    if (dual or v6) cater.io.print("muxd: {s}\n", .{if (dual) "IPv4 and IPv6" else "IPv6"});
    cater.io.print("muxd: TCP {d}, UDP {d}, press q to drain and exit\n", .{ tcp_port, udp_port });
    return loop.serve(services, 0);
}
