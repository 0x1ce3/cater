//! Userspace interface checks. The parent owns the service's control pipe
//! and waits for every child and deferred socket close before reusing ports.
const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const links = cater.abi.net_link;
const native = cater.abi.native;
const sdk = cater.native;
const support = @import("support.zig");
const network = @import("network.zig");
const assert = support.assert;
const passed = support.passed;
const tool = harness.tool;

fn snapshots() void {
    network.waitForCleanup();
    var link: native.LinkInfo = .{};
    var primary: native.NetConfig = .{};
    var local: native.LinkInfo = .{};
    const lo = links.loopback;
    assert(sdk.linkInfo(0, &link) == p.negErrno(.ENODEV), "links: unspecified index");
    assert(sdk.linkInfo(links.capacity + 2, &link) == p.negErrno(.ENODEV), "links: missing adapter");
    assert(api.syscall2(native.Sys.link_info, 1 << 32, 0) == p.negErrno(.EINVAL), "links: truncated selector");
    assert(api.syscall2(native.Sys.link_info, lo, 0) == p.negErrno(.EFAULT), "links: copy fault");
    assert(sdk.netConfig(&primary) == 0 and sdk.linkInfo(links.ethernet, &link) == 0, "links: primary device");
    assert(link.index == 1 and link.irq != 0 and link.flags & 1 != 0 and link.mtu == 1500, "links: primary status");
    assert(link.config.info.address == primary.info.address and link.config.info.gateway == primary.info.gateway and
        link.config.dns == primary.dns and std.mem.eql(u8, &link.config.info.mac, &primary.info.mac), "links: primary lease");
    assert(sdk.linkInfo(lo, &local) == 0 and local.index == lo and local.irq == 0 and local.flags & 8 != 0 and
        local.config.info.address == native.loopback_address and local.config.info.prefix_len == 8, "links: loopback identity");
    var neighbors: [1]native.Neighbor6 = undefined;
    assert(sdk.linkNeighbors(lo, &neighbors) == p.negErrno(.ENODEV), "links: loopback cache");
    assert(sdk.linkNeighbors(1, neighbors[0..0]) == 0, "links: empty cache buffer");
    const count = sdk.linkNeighbors(1, &neighbors);
    assert(count == 0 or count == 1, "links: bounded neighbor count");
    assert(sdk.pingOn(lo, 0x7f010203) >= 0 and sdk.ping6On(lo, .loopback, 0) >= 0, "links: echo");
    assert(sdk.pingOn(1, native.loopback_address) == p.negErrno(.ENODEV), "links: wrong IPv4 device");
    assert(sdk.ping6On(1, .loopback, 0) == p.negErrno(.ENODEV), "links: wrong IPv6 device");
    var after: native.LinkInfo = .{};
    assert(sdk.linkInfo(lo, &after) == 0 and after.config.info.rx_frames == local.config.info.rx_frames + 2 and
        after.ipv6.local == local.ipv6.local + 2, "links: independent local counters");
    for ([_]u16{ p.AF_INET, p.AF_INET6 }) |family| {
        const fd = api.socket(family, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
        assert(fd >= 0 and api.boundInterface(@intCast(fd)) == 0, "links: automatic device");
        assert(api.bindInterface(@intCast(fd), lo) == 0 and api.boundInterface(@intCast(fd)) == lo, "links: select loopback");
        assert(api.bindInterface(@intCast(fd), 0) == 0 and api.close(@intCast(fd)) == 0, "links: release device");
    }
}

fn commands() void {
    tool(&.{ "/bin/netinfo", "-a", "-i", "lo" }, 0, "::1/128  ifindex=2");
    tool(&.{ "/bin/netinfo", "-i", "eth0" }, 0, "mtu=1500 up");
    tool(&.{ "/bin/netinfo", "-i", "eth7" }, 2, "usage:");
    tool(&.{ "/bin/ping", "-I", "lo", "127.1.2.3" }, 0, "Reply from 127.1.2.3");
    tool(&.{ "/bin/ping", "-6", "-I", "lo", "::1" }, 0, "Reply from ::1");
    tool(&.{ "/bin/ping", "-I", "lo", "-I", "eth0" }, 2, "usage:");
    tool(&.{ "/bin/busybox", "ifconfig", "lo" }, 0, "inet6 addr: ::1/128 Scope:Host");
    tool(&.{ "/bin/busybox", "ifconfig", "eth0" }, 0, "RX bytes:");
    tool(&.{ "/bin/busybox", "route", "-n" }, 0, "eth0");
    tool(&.{ "/bin/busybox", "route", "-A", "inet6", "-n" }, 0, "::1/128");
}

fn echo() void {
    const port = 43128;
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "links: control pipe");
    const mux = network.Listener.startWithInput(&.{ "/bin/muxd", "--dual", "-I", "lo", "43128", "43128" }, pipe[0]);
    _ = api.close(pipe[0]);
    network.waitForEndpoint6(port, false);
    network.waitForEndpoint6(port, true);
    _ = network.waitForEndpoint(port, .listen, 0);
    _ = network.waitForEndpoint(port, .udp_bound, 0);
    const payload = "bound\x00\xff\n";
    harness.captureTool(&.{ "/bin/tcp", "-I", "lo", "127.1.2.3", "43128", "-" }, payload, 0, payload, true);
    harness.captureTool(&.{ "/bin/tcp", "-I", "lo", "-6", "::1", "43128", "-" }, payload, 0, payload, true);
    tool(&.{ "/bin/udp", "-I", "lo", "--info", "localhost", "43128", "link4" }, 0, "ifindex=2");
    tool(&.{ "/bin/udp", "-6", "-I", "lo", "--info", "::1", "43128", "link6" }, 0, "ifindex=2");
    assert(api.write(pipe[1], "q") == 1 and api.close(pipe[1]) == 0, "links: drain mux");
    mux.finish("muxd: streams=2 datagrams=2 ", "\n");
}

/// Exercise both subnets and both Linux runtimes on the normal boot path.
pub fn run() void {
    snapshots();
    cater.io.writeAll(1, passed(197) ++ "Interface snapshots, native selectors, malformed indexes and local probes\n");
    network.probe("--links-options", "links options passed\n");
    cater.io.writeAll(1, passed(198) ++ "Socket device binding, index and name options across aliases and both families\n");
    network.probe("--links-records", "links records passed\n");
    cater.io.writeAll(1, passed(199) ++ "Network file snapshots, retained counters and scoped process views\n");
    commands();
    cater.io.writeAll(1, passed(200) ++ "Interface diagnostics, BusyBox addresses, routes and named echo probes\n");
    echo();
    cater.io.writeAll(1, passed(201) ++ "Device-bound dual family service, local TCP and UDP clients and graceful close\n");
}
