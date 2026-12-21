//! Userspace ICMP echo command. Send one bounded probe through the native
//! API. The kernel keeps ownership of the network device and packet buffers.

const cater = @import("cater");
const posix = cater.abi.posix;

fn ping6(args: []const [:0]const u8) u8 {
    if (args.len > 1) return usage();
    const target: cater.ipv6.Scoped = if (args.len == 0) blk: {
        var info: cater.abi.native.Ipv6Info = .{};
        const rc = cater.native.ipv6Info(&info);
        if (rc < 0) return failure(rc);
        if (info.router.isAny()) return failure(posix.negErrno(.ENETUNREACH));
        break :blk .{ .address = info.router, .scope = cater.abi.native.ethernet_index };
    } else cater.native.resolveScoped(args[0]) catch |err| {
        if (err == error.InvalidName) return usage();
        cater.io.eprint("ping: {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    const rtt = cater.native.ping6(target.address, target.scope);
    if (rtt < 0) return failure(rtt);
    var buf: [39]u8 = undefined;
    cater.io.print("Reply from {s}", .{cater.ipv6.format(target.address, &buf)});
    if (target.scope != 0) cater.io.print("%{d}", .{target.scope});
    cater.io.print("  time={d} us\n", .{rtt});
    return 0;
}

/// Ping an address, hostname or default router.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len >= 2 and @import("std").mem.eql(u8, args[1], "-6")) return ping6(args[2..]);
    if (args.len == 2 and @import("std").mem.indexOfScalar(u8, args[1], ':') != null) return ping6(args[1..]);
    if (args.len > 2) return usage();
    const ip = if (args.len == 2)
        cater.ipv4.parse(args[1]) orelse cater.native.resolve(args[1]) catch |err| {
            cater.io.eprint("ping: {s}: {s}\n", .{ args[1], @errorName(err) });
            return 1;
        }
    else blk: {
        var info: cater.abi.native.NetInfo = .{};
        const rc = cater.native.netInfo(&info);
        if (rc < 0) return failure(rc);
        break :blk info.gateway;
    };
    const rtt = cater.native.ping(ip);
    if (rtt < 0) return failure(rtt);
    var buf: [15]u8 = undefined;
    cater.io.print("Reply from {s}  time={d} us\n", .{ cater.ipv4.format(ip, &buf), rtt });
    return 0;
}

fn usage() u8 {
    cater.io.eprint("usage: ping [address or hostname]\n       ping -6 [IPv6-address[%zone]|hostname]\n", .{});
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
