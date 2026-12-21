//! Foreground userspace TCP and UDP echo service. One nonblocking loop owns
//! both sockets and observes stdin for a graceful shutdown request.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: muxd [tcp-port udp-port]\n", .{});
    return 2;
}

fn bind(kind: u32, port: u16) i64 {
    const fd = api.socket(p.AF_INET, kind | p.SOCK_NONBLOCK | p.SOCK_CLOEXEC, 0);
    if (fd < 0) return fd;
    const result = api.bind(@intCast(fd), &p.SockAddrIn.init(0, port));
    if (result >= 0) return fd;
    _ = api.close(@intCast(fd));
    return result;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("muxd: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

/// Run until stdin supplies q or closes. A pipe can control the service too.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 1 and args.len != 3) return usage();
    const tcp_port = if (args.len == 3) std.fmt.parseInt(u16, args[1], 10) catch return usage() else 2222;
    const udp_port = if (args.len == 3) std.fmt.parseInt(u16, args[2], 10) catch return usage() else 2223;
    if (tcp_port == 0 or udp_port == 0) return usage();
    const udp = bind(p.SOCK_DGRAM, udp_port);
    if (udp < 0) return fail("bind UDP", udp);
    defer _ = api.close(@intCast(udp));
    const prepared = @import("echo_loop.zig").Datagram.prepare(@intCast(udp));
    if (prepared < 0) return fail("UDP packet info", prepared);
    const tcp = bind(p.SOCK_STREAM, tcp_port);
    if (tcp < 0) return fail("bind TCP", tcp);
    const rc = api.listen(@intCast(tcp), 8);
    if (rc < 0) return fail("listen", rc);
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
    cater.io.print("muxd: TCP {d}, UDP {d}, press q to drain and exit\n", .{ tcp_port, udp_port });
    return @import("echo_loop.zig").serve(@intCast(tcp), 0, @intCast(udp));
}
