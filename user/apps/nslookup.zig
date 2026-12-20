//! Userspace DNS lookup command. The resolver uses caller-owned buffers
//! and obtains the default nameserver from a single DHCP snapshot.

const cater = @import("cater");

/// Prints the first matching IPv4 answer for a hostname.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 2) {
        cater.io.eprint("usage: nslookup <hostname>\n", .{});
        return 2;
    }
    const ip = cater.native.resolve(args[1]) catch |err| {
        cater.io.eprint("nslookup: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    var buf: [15]u8 = undefined;
    cater.io.print("{s}  {s}\n", .{ args[1], cater.ipv4.format(ip, &buf) });
    return 0;
}
