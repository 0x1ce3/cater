//! Userspace DNS lookup. The record type and the numeric server's address
//! family are independent. Each lookup owns its sockets and result buffer.
const std = @import("std");
const cater = @import("cater");

fn usage() u8 {
    cater.io.eprint("usage: nslookup [-6] <hostname> [server [port]]\n", .{});
    return 2;
}

fn report(host: []const u8, err: anyerror) u8 {
    cater.io.eprint("nslookup: {s}: {s}\n", .{ host, @errorName(err) });
    return 1;
}

/// Print the first matching A or AAAA answer, including explicit queries.
pub fn main(argv: []const [:0]const u8) u8 {
    const v6 = argv.len > 1 and std.mem.eql(u8, argv[1], "-6");
    const args = argv[if (v6) @as(usize, 2) else 1..];
    if (args.len == 0 or args.len > 3 or args[0].len == 0 or args[0][0] == '-') return usage();
    const host = args[0];
    const port = if (args.len == 3) std.fmt.parseInt(u16, args[2], 10) catch return usage() else 53;
    if (port == 0) return usage();
    const server: ?cater.Endpoint = if (args.len >= 2) cater.Endpoint.parse(args[1], port) orelse return usage() else null;
    if (v6) {
        const ip = (if (server) |peer| cater.native.lookup6(host, peer) else cater.native.resolve6(host)) catch |err| return report(host, err);
        var buf: [39]u8 = undefined;
        cater.io.print("{s}  {s}\n", .{ host, cater.ipv6.format(ip, &buf) });
    } else {
        const ip = (if (server) |peer| cater.resolver.lookup(u32, host, peer) else cater.native.resolve(host)) catch |err| return report(host, err);
        var buf: [15]u8 = undefined;
        cater.io.print("{s}  {s}\n", .{ host, cater.ipv4.format(ip, &buf) });
    }
    return 0;
}
