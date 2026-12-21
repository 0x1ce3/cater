//! Userspace interface diagnostics. Read copied snapshots so output never
//! holds a kernel lock or borrows a live device buffer.

const cater = @import("cater");

/// Display local packet counters and the optional Ethernet interface.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 1) {
        cater.io.eprint("usage: netinfo\n", .{});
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
