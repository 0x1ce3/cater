//! Userspace ICMP echo command. Send one bounded probe through the native
//! API. The kernel keeps ownership of the network device and packet buffers.

const cater = @import("cater");
const posix = cater.abi.posix;

fn ping6(index: u32, args: []const [:0]const u8) u8 {
    if (args.len > 1) return usage();
    const target: cater.ipv6.Scoped = if (args.len == 0) blk: {
        var link: cater.abi.native.LinkInfo = .{};
        const rc = cater.native.linkInfo(if (index != 0) index else cater.abi.net_link.ethernet, &link);
        const info = link.ipv6;
        if (rc < 0) return failure(rc);
        if (info.router.isAny()) return failure(posix.negErrno(.ENETUNREACH));
        break :blk .{ .address = info.router, .scope = link.index };
    } else cater.native.resolveScopedOn(args[0], index) catch |err| {
        if (err == error.InvalidName) return usage();
        cater.io.eprint("ping: {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    const rtt = cater.native.ping6On(index, target.address, target.scope);
    if (rtt < 0) return failure(rtt);
    var buf: [39]u8 = undefined;
    cater.io.print("Reply from {s}", .{cater.ipv6.format(target.address, &buf)});
    if (target.scope != 0) cater.io.print("%{d}", .{target.scope});
    cater.io.print("  time={d} us\n", .{rtt});
    return 0;
}

/// Ping an address, hostname or default router.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    const args = opts.args;
    if (args.len > 1) return usage();
    if (opts.v6 or (args.len == 1 and @import("std").mem.indexOfScalar(u8, args[0], ':') != null))
        return ping6(opts.index, args);
    const ip = if (args.len == 1)
        cater.ipv4.parse(args[0]) orelse cater.native.resolveOn(args[0], opts.index) catch |err| {
            cater.io.eprint("ping: {s}: {s}\n", .{ args[0], @errorName(err) });
            return 1;
        }
    else blk: {
        var link: cater.abi.native.LinkInfo = .{};
        const rc = cater.native.linkInfo(if (opts.index != 0) opts.index else cater.abi.net_link.ethernet, &link);
        if (rc < 0) return failure(rc);
        if (link.config.info.gateway == 0) return failure(posix.negErrno(.ENETUNREACH));
        break :blk link.config.info.gateway;
    };
    const rtt = cater.native.pingOn(opts.index, ip);
    if (rtt < 0) return failure(rtt);
    var buf: [15]u8 = undefined;
    cater.io.print("Reply from {s}  time={d} us\n", .{ cater.ipv4.format(ip, &buf), rtt });
    return 0;
}

fn usage() u8 {
    cater.io.eprint("usage: ping [-I interface] [address or hostname]\n       ping -6 [-I interface] [IPv6-address[%zone]|hostname]\n", .{});
    return 2;
}

fn failure(rc: i64) u8 {
    const msg: []const u8 = switch (rc) {
        posix.negErrno(.ENODEV) => "no network device",
        posix.negErrno(.EINVAL) => "expected a unicast address",
        posix.negErrno(.ENETUNREACH) => "network unreachable",
        posix.negErrno(.EHOSTUNREACH) => "host unreachable",
        posix.negErrno(.ETIMEDOUT) => "request timed out",
        posix.negErrno(.EBUSY) => "another network request is in progress",
        posix.negErrno(.EAGAIN) => "waiting for DHCP",
        else => "network device error",
    };
    cater.io.eprint("ping: {s}\n", .{msg});
    return 1;
}
