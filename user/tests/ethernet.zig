//! U-mode Ethernet and DNS probes. PID 1 waits for a lease before testing the host gateway.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const native = cater.abi.native;
const support = @import("support.zig");
const passed = support.passed;
const assert = support.assert;
const network = @import("network.zig");

// The same kernel image exercises MMIO and PCI configurations. The host
// runner checks the reported PCI topology against the devices it requested.
fn checkPciInventory() void {
    var entry: native.PciInfo = undefined;
    assert(cater.posix.syscall2(native.Sys.pci_info, 0, 0) == posix.negErrno(.EFAULT), "suite9: PCI output pointer");
    assert(cater.native.pciInfo(std.math.maxInt(u64), &entry) == 0, "suite9: PCI index bounds");
    var count: u64 = 0;
    var disks: u32 = 0;
    var nics: u32 = 0;
    var sources: u32 = 0;
    var bridged = false;
    while (count < 65536) : (count += 1) {
        const rc = cater.native.pciInfo(count, &entry);
        if (rc == 0) break;
        assert(rc == 1 and entry.vendor != 0xffff and entry.slot < 32 and entry.function < 8, "suite9: invalid PCI entry");
        if (entry.vendor != 0x1af4) continue;
        if (entry.device == 0x1042) disks += 1;
        if (entry.device == 0x1044) {
            assert(entry.irq > 0, "suite9: PCI entropy has no IRQ");
            sources += 1;
        }
        if (entry.device == 0x1041) {
            assert(entry.irq > 0, "suite9: PCI Ethernet has no IRQ");
            nics += 1;
            bridged = entry.bus != 0;
        }
    }
    assert(count > 0 and count < 65536, "suite9: incomplete PCI enumeration");
    cater.io.print("[UTEST] PCI inventory: disks={d} nics={d} bridged={}\n", .{ disks, nics, bridged });
    cater.io.print("[UTEST] PCI entropy devices={d}\n", .{sources});
}

/// Exercise network.
pub fn checkNetwork() void {
    checkPciInventory();
    var config: native.NetConfig = .{};
    for (0..600) |_| {
        assert(cater.native.netConfig(&config) == 0, "suite9: no interface configuration");
        if (config.lease_seconds != 0) break;
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    if (config.lease_seconds == 0 or config.dns == 0) {
        cater.io.eprint("[UTEST] DHCP timeout: RX {d}, TX {d}, IRQs {d}\n", .{ config.info.rx_frames, config.info.tx_frames, config.info.interrupts });
        cater.native.debugPoweroff(1);
    }
    var before: native.NetInfo = .{};
    assert(cater.native.netInfo(&before) == 0, "suite9: no network interface");
    const alternate = before.address == 0x0a2a012a;
    assert(if (alternate)
        before.gateway == 0x0a2a0002 and before.prefix_len == 16 and config.dns == 0x0a2a0003
    else
        before.address == 0x0a00020f and before.gateway == 0x0a000202 and before.prefix_len == 24 and config.dns == 0x0a000203, "suite9: IPv4 config");
    assert(mem.eql(u8, &before.mac, "\x52\x54\x00\xca\x7e\x15"), "suite9: MAC mismatch");
    assert(cater.posix.syscall1(native.Sys.net_info, 0) == posix.negErrno(.EFAULT), "suite9: bad output accepted");
    assert(cater.native.ping(0xffffffff) == posix.negErrno(.EINVAL), "suite9: broadcast accepted");
    const first = cater.native.ping(before.gateway);
    assert(first >= 0, "suite9: gateway ARP or ICMP failed");
    // Cross both 8-entry ring boundaries and reuse the resolved neighbor.
    for (0..9) |_| assert(cater.native.ping(before.gateway) >= 0, "suite9: repeated ping failed");
    var after: native.NetInfo = .{};
    assert(cater.native.netInfo(&after) == 0, "suite9: network snapshot failed");
    assert(after.interrupts > before.interrupts and after.tx_frames >= before.tx_frames + 11 and
        after.rx_frames >= before.rx_frames + 11, "suite9: missing interrupt or ring completions");
    cater.io.print(passed(9) ++ "VirtIO Ethernet, ARP and ICMP (10 replies, first RTT {d} us)\n", .{first});
}

/// Exercise DNS.
pub fn checkDns() void {
    var config: native.NetConfig = .{};
    assert(cater.native.netConfig(&config) == 0, "suite10: missing DHCP config");
    const gateway = config.info.gateway;
    const sys = native.Sys.udp_exchange;
    assert(cater.posix.syscall1(native.Sys.net_config, 0) == posix.negErrno(.EFAULT), "suite10: bad config pointer");
    assert(cater.posix.syscall6(sys, gateway, 0, 0, 0, 0, 0) == posix.negErrno(.EINVAL), "suite10: accepted port zero");
    assert(cater.posix.syscall6(sys, gateway, 53, 0, 1473, 0, 0) == posix.negErrno(.EINVAL), "suite10: accepted oversized UDP");
    assert(cater.posix.syscall6(sys, gateway, 53, 0, 1, 0, 0) == posix.negErrno(.EFAULT), "suite10: invalid request pointer");
    const query = "\xca\x7e\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
    assert(cater.posix.syscall6(sys, gateway, 53535, @intFromPtr(query.ptr), query.len, 0, 512) == posix.negErrno(.EFAULT), "suite10: invalid reply pointer");
    var short: [1]u8 = .{0xaa};
    assert(cater.native.udpExchange(gateway, 53535, query, &short) == posix.negErrno(.EINVAL) and short[0] == 0xaa, "suite10: truncated UDP reply");
    const answer = cater.native.lookup("cater.test", gateway, 53535) catch |err| {
        cater.io.eprint("DNS lookup failed: {s}\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(answer == 0xc0000211, "suite10: wrong A record");
    const ip6 = cater.native.lookup6("cater.test", .init4(gateway, 53535)) catch |err| {
        cater.io.eprint("suite10: AAAA lookup failed ({s})\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(ip6.eql(cater.ipv6.parse("2001:db8::11").?), "suite10: AAAA record over IPv4");
    var addr: [15]u8 = undefined;
    cater.io.print(passed(10) ++ "DHCP, UDP and DNS (lease {s}/{d}, cater.test = 192.0.2.17)\n", .{
        cater.ipv4.format(config.info.address, &addr), config.info.prefix_len,
    });
}
