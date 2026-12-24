//! Userspace routing acceptance. A lookup owns its socket until completion.
//! Compare replies against the current lease, independent of the test subnet.

const cater = @import("cater");
const routes = cater.routes;
const p = cater.abi.posix;
const links = cater.abi.net_link;
const support = @import("support.zig");
const network = @import("network.zig");
const assert = support.assert;
const passed = support.passed;
const tool = @import("command.zig").tool;

fn sdk() void {
    var config: cater.abi.native.NetConfig = .{};
    assert(cater.native.netConfig(&config) == 0, "routes: primary lease");
    var table: [routes.capacity]routes.Route = undefined;
    const count = routes.list(p.AF_UNSPEC, 0, &table) catch 0;
    var defaults: usize = 0;
    var local = false;
    for (table[0..count]) |row| {
        if (row.destination == .v6) {
            if (row.destination.v6.isLoopback()) {
                assert(row.index == links.loopback and row.kind == .local and row.bits == 128, "routes: IPv6 loopback");
                local = true;
            }
        } else if (row.bits == 0 and row.index == links.ethernet) {
            assert(row.kind == .unicast and row.table == 254 and row.gateway != null and row.source != null, "routes: IPv4 default");
            assert(row.gateway.?.v4 == config.info.gateway and row.source.?.v4 == config.info.address, "routes: DHCP route");
            defaults += 1;
        }
    }
    assert(local and defaults == 1, "routes: missing local or default");
    assert((routes.list(p.AF_INET, links.loopback, &table) catch 0) == 2, "routes: filtered count");
    for (table[0..2]) |row| assert(row.index == links.loopback and row.table == 255 and row.kind == .local, "routes: local filter");
    if (routes.list(p.AF_UNSPEC, 0, table[0..1])) |_| {
        assert(false, "routes: short table reported success");
    } else |err| assert(err == error.BufferTooSmall, "routes: short table error");
    const next = routes.lookup(.{ .v4 = 0xc0000201 }, 0) catch return assert(false, "routes: public lookup");
    assert(next.index == links.ethernet and next.bits == 32 and next.gateway != null and next.gateway.?.v4 == config.info.gateway, "routes: next hop");
    const direct = routes.lookup(.{ .v4 = config.info.gateway }, 0) catch return assert(false, "routes: direct lookup");
    assert(direct.gateway == null and direct.destination.v4 == config.info.gateway, "routes: direct gateway");
    const group = routes.lookup(.{ .v6 = .all_nodes }, links.loopback) catch return assert(false, "routes: scoped group");
    assert(group.index == links.loopback and group.kind == .multicast and group.gateway == null and group.source.?.v6.isLoopback(), "routes: scoped source");
}

fn commands() void {
    tool(&.{ "/bin/netinfo", "-r", "-a", "-i", "lo" }, 0, "local ::1 dev lo src ::1");
    tool(&.{ "/bin/netinfo", "-r", "127.1.2.3" }, 0, "local 127.1.2.3 dev lo src 127.0.0.1");
    tool(&.{ "/bin/netinfo", "-r", "255.255.255.255" }, 0, "broadcast 255.255.255.255 dev eth0");
    tool(&.{ "/bin/netinfo", "-r", "-i", "lo", "192.0.2.1" }, 1, "network unreachable");
    tool(&.{ "/bin/netinfo", "-r", "-i", "99" }, 1, "interface unavailable");
    tool(&.{ "/bin/netinfo", "-r", "-6", "127.0.0.1" }, 2, "usage:");
    tool(&.{ "/bin/netinfo", "-r", "-i", "lo", "fe80::2%eth0" }, 2, "usage:");
    tool(&.{ "/bin/netinfo", "-r", "bad" }, 2, "usage:");
    tool(&.{ "/bin/busybox", "ip", "link", "show", "dev", "eth0" }, 0, "mtu 1500 state UP");
    tool(&.{ "/bin/busybox", "ip", "addr", "show", "dev", "lo" }, 0, "inet 127.0.0.1/8 scope host lo");
    tool(&.{ "/bin/busybox", "ip", "route", "get", "127.1.2.3" }, 0, "local 127.1.2.3 dev lo table local");
    tool(&.{ "/usr/bin/busybox", "ip", "-6", "route", "get", "::1" }, 0, "local ::1 dev lo table local");
}

/// Run all Linux probes against both musl runtimes and compare native tools.
pub fn run() void {
    network.probe("--netlink-interfaces", "netlink interfaces passed\n");
    cater.io.writeAll(1, passed(202) ++ "Linux interface enumeration, getifaddrs masks and scoped addresses\n");
    network.probe("--netlink-socket", "netlink socket passed\n");
    cater.io.writeAll(1, passed(203) ++ "Routing socket lifecycle, port collisions and descriptor aliases\n");
    network.probe("--netlink-dump", "netlink dump passed\n");
    cater.io.writeAll(1, passed(204) ++ "Multipart routing dumps, scatter, truncation, copy rollback and message batches\n");
    network.probe("--netlink-errors", "netlink errors passed\n");
    cater.io.writeAll(1, passed(205) ++ "Routing error replies, read-only operations and queue saturation\n");
    network.probe("--netlink-concurrent", "netlink concurrent passed\n");
    cater.io.writeAll(1, passed(206) ++ "Concurrent network enumeration, shared readers, epoll and timed waits\n");
    network.probe("--netlink-routes", "netlink routes passed\n");
    cater.io.writeAll(1, passed(207) ++ "Linux route queries, link selectors and network byte order\n");
    sdk();
    cater.io.writeAll(1, passed(208) ++ "Cater route SDK, table bounds, local addresses and next hops\n");
    commands();
    cater.io.writeAll(1, passed(209) ++ "Route diagnostics, BusyBox ip and scoped destination queries\n");
}
