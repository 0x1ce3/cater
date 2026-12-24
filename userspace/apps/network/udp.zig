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
        \\usage: udp [-6] [-I interface] [--info] [--ttl N] [--tos N] <host> <port> <message> [timeout-ms]
        \\       udp [-6] [-I interface] --send [--broadcast] [--interface IF] [--ttl N] [--tos N] [--no-loop] <host> <port> <message>
        \\       udp [-6] [-I interface] --listen [--interface IF] [--info] <address> <port> [count [timeout-ms]]
        \\       IF is lo, eth0 through eth3 or a local IPv4 address. IPv6 also accepts %zone.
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
    if (cater.abi.net_link.lookup(arg)) |id| return .{ .index = @intCast(id) };
    return .{ .address = cater.ipv4.parse(arg) orelse return null };
}

/// Exchange one datagram, send without waiting or receive a bounded count.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    var args = opts.args;
    const v6 = opts.v6;
    var mode: Mode = .exchange;
    var detailed = false;
    var broadcast = false;
    var loop = true;
    var interface: ?udp.Interface = null;
    var options = udp.SendOptions{};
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
    if (v6 or std.mem.indexOfScalar(u8, args[0], ':') != null) {
        if (broadcast) return usage();
        return run6(opts.index, mode, args, port, wait, interface, loop, detailed, options);
    }
    const ip = cater.ipv4.parse(args[0]) orelse if (mode == .listen) return usage() else cater.native.resolveOn(args[0], opts.index) catch |err| {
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
    if (opts.index != 0) {
        const selected = api.bindInterface(fd, opts.index);
        if (selected < 0) return fail("interface", selected);
    }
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

fn run6(device: u32, mode: Mode, args: []const [:0]const u8, port: u16, wait: u32, interface: ?udp.Interface, loop: bool, detailed: bool, options: udp.SendOptions) u8 {
    if (mode == .listen and !std.ascii.eqlIgnoreCase(args[0], "localhost") and cater.ipv6.parseScoped(args[0]) == null)
        return usage();
    const target = cater.native.resolveScopedOn(args[0], device) catch |err| {
        if (err == error.InvalidName) return usage();
        cater.io.eprint("udp: {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    const group = target.address.isMulticast();
    const index: u32 = if (interface) |requested| blk: {
        if (requested.address != 0 or !target.address.scoped()) return usage();
        if (target.scope != 0 and target.scope != requested.index) return usage();
        break :blk @intCast(requested.index);
    } else target.scope;
    if ((group and mode == .exchange) or (!group and !loop)) return usage();
    if (mode == .send and (args.len != 3 or detailed)) return usage();
    if (mode != .listen and (args.len < 3 or args[2].len > native.udp6_max_payload)) return usage();
    if (mode == .listen and (options.ttl != null or options.tos != null or !loop)) return usage();
    const count = if (mode == .listen and args.len >= 3) std.fmt.parseInt(u32, args[2], 10) catch return usage() else 1;
    if (count == 0) return usage();
    const rc = api.socket(p.AF_INET6, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return fail("socket", rc);
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    if (device != 0) {
        const selected = api.bindInterface(fd, device);
        if (selected < 0) return fail("interface", selected);
    }
    const dest = p.SockAddrIn6.init(target.address, port, index);
    const timeout = api.setReceiveTimeout(fd, @as(u64, wait) * 1000);
    if (timeout < 0) return fail("timeout", timeout);
    if (detailed) {
        const enabled = cater.udp6.enableInfo(fd);
        if (enabled < 0) return fail("metadata", enabled);
    }
    if (mode == .listen) {
        const reuse = udp.reuseAddress(fd, true);
        if (reuse < 0) return fail("reuse address", reuse);
        const all = cater.udp6.multicastAll(fd, false);
        if (all < 0) return fail("multicast filter", all);
        const bound = api.bind6(fd, &dest);
        if (bound < 0) return fail("bind", bound);
        if (group) {
            const joined = cater.udp6.join(fd, target.address, index);
            if (joined < 0) return fail("join", joined);
        }
        cater.io.eprint("udp: listening on [{s}]:{d}\n", .{ args[0], port });
    } else {
        if (group) {
            const selected = cater.udp6.multicastInterface(fd, index);
            if (selected < 0) return fail("interface", selected);
            const looped = cater.udp6.multicastLoop(fd, loop);
            if (looped < 0) return fail("multicast loop", looped);
        }
        const connected = api.connect6(fd, &dest);
        if (connected < 0) return fail("connect", connected);
        const sent = cater.udp6.send(fd, null, args[2], .{ .hops = options.ttl, .traffic = options.tos }, 0);
        if (sent != args[2].len) return fail("send", sent);
        if (mode == .send) return 0;
    }
    for (0..count) |_| {
        const result = receive6(fd, detailed, wait);
        if (result != 0) return result;
    }
    return 0;
}

fn receive6(fd: i32, detailed: bool, wait: u32) u8 {
    var bytes: [native.udp6_max_payload]u8 = undefined;
    var info: cater.udp6.Info = .{};
    const n = if (detailed) cater.udp6.receive(fd, &bytes, &info, 0) else api.read(fd, &bytes);
    if (n == p.negErrno(.EAGAIN)) {
        cater.io.eprint("udp: no reply within {d} ms\n", .{wait});
        return 1;
    }
    if (n < 0) return fail("receive", n);
    if (detailed) {
        const destination = info.destination orelse return fail("destination", p.negErrno(.EIO));
        const packet = info.packet orelse return fail("interface", p.negErrno(.EIO));
        const stamp = info.timestamp orelse return fail("timestamp", p.negErrno(.EIO));
        var buf: [39]u8 = undefined;
        cater.io.eprint("udp: dst=[{s}]:{d} ifindex={d} hops={d} tclass={d} arrival={d}.{d:0>9} drops={d}\n", .{
            cater.ipv6.format(destination.sin6_addr, &buf), destination.portValue(), packet.ipi6_ifindex,               info.hops orelse 0,
            info.traffic orelse 0,                          stamp.tv_sec,            @as(u64, @intCast(stamp.tv_nsec)), info.overflows,
        });
    }
    cater.io.writeAll(1, bytes[0..@intCast(n)]);
    return 0;
}
