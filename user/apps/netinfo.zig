//! Userspace interface diagnostics. Read copied snapshots so output never
//! holds a kernel lock or borrows a live device buffer.

const cater = @import("cater");

/// Display local packet counters and the optional Ethernet interface.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and @import("std").mem.eql(u8, args[1], "-6")) return ipv6();
    if (args.len != 1) {
        cater.io.eprint("usage: netinfo [-6]\n", .{});
        return 2;
    }
    var local: cater.abi.native.LoopbackInfo = .{};
    const result = cater.native.loopbackInfo(&local);
    if (result < 0) {
        cater.io.eprint("netinfo: loopback unavailable ({d})\n", .{result});
        return 1;
    }
    cater.io.print("lo    127.0.0.1/8  ifindex={d}\n", .{cater.abi.native.loopback_index});
    cater.io.print("  {d} packets  {d} bytes  ICMP {d}  UDP {d}  TCP {d}  dropped {d}\n", .{
        local.packets, local.bytes, local.icmp, local.udp, local.tcp, local.dropped,
    });
    var config: cater.abi.native.NetConfig = .{};
    const rc = cater.native.netConfig(&config);
    const info = config.info;
    if (rc < 0) {
        if (rc == cater.abi.posix.negErrno(.ENODEV)) return 0;
        cater.io.eprint("netinfo: device error ({d})\n", .{rc});
        return 1;
    }
    var addr: [15]u8 = undefined;
    var gateway: [15]u8 = undefined;
    const mac = info.mac;
    cater.io.print("eth0  {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}  ifindex={d}\n", .{
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], cater.abi.native.ethernet_index,
    });
    if (config.lease_seconds == 0) {
        cater.io.print("  Waiting for DHCP\n", .{});
        return 0;
    }
    var dns: [15]u8 = undefined;
    cater.io.print("  DHCP lease {d}s remaining  DNS {s}\n", .{ config.lease_seconds, cater.ipv4.format(config.dns, &dns) });
    cater.io.print("  IPv4 {s}/{d}  gateway {s}\n", .{
        cater.ipv4.format(info.address, &addr), info.prefix_len, cater.ipv4.format(info.gateway, &gateway),
    });
    cater.io.print("  RX {d} frames  TX {d} frames  IRQs {d}\n", .{ info.rx_frames, info.tx_frames, info.interrupts });
    return 0;
}

fn ipv6() u8 {
    const native = cater.abi.native;
    const format = cater.ipv6.format;
    var info: native.Ipv6Info = .{};
    const rc = cater.native.ipv6Info(&info);
    if (rc < 0) {
        cater.io.eprint("netinfo: IPv6 unavailable ({d})\n", .{rc});
        return 1;
    }
    var buf: [39]u8 = undefined;
    cater.io.print("lo    ::1/128  ifindex={d}\n", .{native.loopback_index});
    if (info.link_state != .absent) {
        cater.io.print("eth0  {s}%eth0/64  {s}  ifindex={d} mtu={d} hops={d}\n", .{
            format(info.link, &buf), @tagName(info.link_state), native.ethernet_index, info.mtu, info.hops,
        });
        if (info.global_state != .absent)
            cater.io.print("  address {s}/64  {s}\n", .{ format(info.global, &buf), @tagName(info.global_state) });
        if (info.prefix_len != 0)
            cater.io.print("  on-link {s}/{d}\n", .{ format(info.prefix, &buf), info.prefix_len });
        if (!info.router.isAny()) cater.io.print("  router {s}%eth0\n", .{format(info.router, &buf)});
        if (!info.dns.isAny()) cater.io.print("  DNS {s}\n", .{format(info.dns, &buf)});
    }
    cater.io.print("IPv6  TX {d}  RX {d}  local {d}  dropped {d}\n", .{ info.tx, info.rx, info.local, info.dropped });
    cater.io.print("  Echo sent {d} replies {d}  UDP sent {d} received {d} drops {d}\n", .{
        info.echo_requests, info.echo_replies, info.udp_tx, info.udp_rx, info.udp_drops,
    });
    cater.io.print("  Solicitations {d}  router advertisements {d}  duplicates {d}\n", .{
        info.solicitations, info.advertisements, info.duplicates,
    });
    cater.io.print("  MLD queries {d} reports {d} done {d}\n", .{ info.mld_queries, info.mld_reports, info.mld_done });
    var rows: [native.neighbor_capacity]native.Neighbor6 = undefined;
    const count = cater.native.neighbors6(&rows);
    if (count < 0) {
        cater.io.eprint("netinfo: neighbor query failed ({d})\n", .{count});
        return 1;
    }
    for (rows[0..@intCast(count)]) |row| {
        const mac = row.mac;
        cater.io.print("  {s}  {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}  {s}\n", .{
            format(row.address, &buf), mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], @tagName(row.state),
        });
    }
    return 0;
}
