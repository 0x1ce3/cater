//! Userspace UDP client and group listener. Each command owns one socket
//! and keeps packet output separate from diagnostics and control records.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const udp = cater.udp;
const native = cater.abi.native;

fn usage() u8 {
    cater.io.eprint(
        \\usage: udp [--info] [--ttl N] [--tos N] <host> <port> <message> [timeout-ms]
        \\       udp --send [--broadcast] [--interface IF] [--ttl N] [--tos N] [--no-loop] <host> <port> <message>
        \\       udp --listen [--interface IF] [--info] <address> <port> [count [timeout-ms]]
        \\       IF is lo, eth0 or a local IPv4 address
        \\
    , .{});
    return 2;
}

fn fail(operation: []const u8, code: i64) u8 {
    cater.io.eprint("udp: {s} failed ({d})\n", .{ operation, code });
    return 1;
}

const Mode = enum { exchange, send, listen };

fn parseInterface(arg: []const u8) ?udp.Interface {
    if (std.mem.eql(u8, arg, "lo")) return .{ .index = native.loopback_index };
    if (std.mem.eql(u8, arg, "eth0")) return .{ .index = native.ethernet_index };
    return .{ .address = cater.ipv4.parse(arg) orelse return null };
}

/// Exchange one datagram, send without waiting or receive a bounded count.
pub fn main(argv: []const [:0]const u8) u8 {
    var mode: Mode = .exchange;
    var detailed = false;
    var broadcast = false;
    var loop = true;
    var interface: ?udp.Interface = null;
    var options = udp.SendOptions{};
    var args = argv[1..];
    while (args.len != 0 and std.mem.startsWith(u8, args[0], "--")) {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--info")) {
            detailed = true;
        } else if (std.mem.eql(u8, flag, "--send") and mode == .exchange) {
            mode = .send;
        } else if (std.mem.eql(u8, flag, "--listen") and mode == .exchange) {
            mode = .listen;
        } else if (std.mem.eql(u8, flag, "--broadcast")) {
            broadcast = true;
        } else if (std.mem.eql(u8, flag, "--no-loop")) {
            loop = false;
        } else {
            if (args.len == 0) return usage();
            const arg = args[0];
            args = args[1..];
            if (std.mem.eql(u8, flag, "--interface")) {
                interface = parseInterface(arg) orelse return usage();
            } else if (std.mem.eql(u8, flag, "--ttl")) {
                options.ttl = std.fmt.parseInt(u8, arg, 10) catch return usage();
            } else if (std.mem.eql(u8, flag, "--tos")) {
                options.tos = std.fmt.parseInt(u8, arg, 10) catch return usage();
            } else return usage();
        }
    }
    if (args.len < 2 or args.len > 4) return usage();
    const port = std.fmt.parseInt(u16, args[1], 10) catch return usage();
    const wait = if (args.len == 4) std.fmt.parseInt(u32, args[3], 10) catch return usage() else 2000;
    if (port == 0 or wait == 0) return usage();
    const ip = cater.ipv4.parse(args[0]) orelse if (mode == .listen) return usage() else cater.native.resolve(args[0]) catch |err| {
        cater.io.eprint("udp: {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    const group = ip > 0xe0000000 and ip < 0xf0000000;
    if (!group and (!loop or interface != null or options.ttl == 0)) return usage();
    if ((broadcast and (mode != .send or group)) or (group and mode == .exchange)) return usage();
    if (mode == .send and (args.len != 3 or detailed)) return usage();
    if (mode != .listen and (args.len < 3 or args[2].len > native.udp_max_payload)) return usage();
    if (mode == .listen and (options.ttl != null or options.tos != null or !loop)) return usage();
    const count = if (mode == .listen and args.len >= 3) std.fmt.parseInt(u32, args[2], 10) catch return usage() else 1;
    if (count == 0) return usage();
    const rc = api.socket(p.AF_INET, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return fail("socket", rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    const dest = p.SockAddrIn.init(ip, port);
    if (mode == .listen) {
        const reuse = udp.reuseAddress(fd, true);
        if (reuse < 0) return fail("reuse address", reuse);
        const all = udp.multicastAll(fd, false);
        if (all < 0) return fail("multicast filter", all);
        const bound = api.bind(fd, &dest);
        if (bound < 0) return fail("bind", bound);
        if (group) {
            const joined = udp.join(fd, ip, interface orelse .{});
            if (joined < 0) return fail("join", joined);
        }
    } else {
        if (broadcast) {
            const enabled = udp.broadcast(fd, true);
            if (enabled < 0) return fail("broadcast", enabled);
        }
        if (group) {
            const selected = udp.multicastInterface(fd, interface orelse .{});
            if (selected < 0) return fail("interface", selected);
            const looped = udp.multicastLoop(fd, loop);
            if (looped < 0) return fail("multicast loop", looped);
            const ttl = udp.multicastTtl(fd, options.ttl orelse 1);
            if (ttl < 0) return fail("multicast TTL", ttl);
            options.ttl = null;
        }
        const connected = api.connect(fd, &dest);
        if (connected < 0) return fail("connect", connected);
    }
    const timeout = api.setReceiveTimeout(fd, @as(u64, wait) * 1000);
    if (timeout < 0) return fail("timeout", timeout);
    if (detailed) {
        const enabled = udp.enableInfo(fd);
        if (enabled < 0) return fail("metadata", enabled);
    }
    if (mode != .listen) {
        const sent = udp.send(fd, null, args[2], options, 0);
        if (sent != args[2].len) return fail("send", sent);
        if (mode == .send) return 0;
    } else {
        cater.io.eprint("udp: listening on {s}:{d}\n", .{ args[0], port });
    }
    for (0..count) |_| {
        const status = receive(fd, detailed, wait);
        if (status != 0) return status;
    }
    return 0;
}

fn receive(fd: i32, detailed: bool, wait: u32) u8 {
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
