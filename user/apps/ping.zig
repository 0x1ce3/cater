//! Userspace ICMP echo command. Send one bounded probe through the native
//! API. The kernel keeps ownership of the network device and packet buffers.

const cater = @import("cater");
const posix = cater.abi.posix;

/// Pings a hostname, an IPv4 address or the default gateway.
pub fn main(args: []const [:0]const u8) u8 {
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
    cater.io.eprint("usage: ping [address or hostname]\n", .{});
    return 2;
}

fn failure(rc: i64) u8 {
    const msg: []const u8 = switch (rc) {
        posix.negErrno(.ENODEV) => "no network device",
        posix.negErrno(.EINVAL) => "expected a remote unicast IPv4 address",
        posix.negErrno(.ETIMEDOUT) => "request timed out",
        posix.negErrno(.EBUSY) => "another network request is in progress",
        posix.negErrno(.EAGAIN) => "waiting for DHCP",
        else => "network device error",
    };
    cater.io.eprint("ping: {s}\n", .{msg});
    return 1;
}
