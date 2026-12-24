//! Userspace IPv6 acceptance. Local exchanges avoid external peers. On
//! both SLIRP boots the address checks also require a live advertisement.
//! The parent owns the listener, descriptor snapshots and wait status.
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const native = cater.abi.native;
const udp = cater.udp6;
const support = @import("support.zig");
const network = @import("network.zig");
const assert = support.assert;
const passed = support.passed;
const lo = native.loopback_index;
const port = 43126;
const group = cater.abi.ipv6.Address.fromWords(.{ 0xff02, 0, 0, 0, 0, 0, 0, 0xca7e });

fn snapshot() native.Ipv6Info {
    var info: native.Ipv6Info = .{};
    assert(cater.native.ipv6Info(&info) == 0, "ipv6: snapshot");
    return info;
}

fn configuration() void {
    const before = snapshot();
    const link = before.link;
    assert(before.link_state == .preferred and link.isLinkLocal() and before.duplicates == 0, "ipv6: link-local address");
    assert(before.global_state == .preferred and before.prefix_len == 64 and
        before.global.matches(before.prefix, before.prefix_len), "ipv6: prefix and address");
    assert(before.advertisements > 0 and before.router.isLinkLocal() and before.mld_reports > 0, "ipv6: router");
    assert(api.syscall1(native.Sys.ipv6_info, 0) == p.negErrno(.EFAULT), "ipv6: state fault");
    assert(api.syscall2(native.Sys.ping6, 0, 0) == p.negErrno(.EFAULT), "ipv6: echo fault");
    assert(api.syscall2(native.Sys.neighbors6, 0, 0) == 0, "ipv6: empty snapshot");
    var rows: [native.neighbor_capacity]native.Neighbor6 = undefined;
    const count = cater.native.neighbors6(&rows);
    assert(count > 0 and count <= rows.len, "ipv6: neighbors");
    var found = false;
    for (rows[0..@intCast(count)]) |row| {
        if (row.address.eql(before.router) and row.state != .failed) found = true;
    }
    assert(found and api.syscall2(native.Sys.neighbors6, 0, 1) == p.negErrno(.EFAULT), "ipv6: router neighbor");
    assert(cater.native.ping6(.loopback, 0) >= 0 and cater.native.ping6(link, native.ethernet_index) >= 0 and
        cater.native.ping6(before.global, 0) >= 0, "ipv6: local echo");
    assert(cater.native.ping6(.loopback, native.ethernet_index) == p.negErrno(.ENODEV), "ipv6: conflicting zone");
    const after = snapshot();
    assert(after.local == before.local + 6 and after.echo_replies == before.echo_replies + 3 and
        after.tx == before.tx and after.rx == before.rx, "ipv6: echo isolation");
}

fn open() i32 {
    const fd = api.socket(p.AF_INET6, p.SOCK_DGRAM | p.SOCK_CLOEXEC, p.IPPROTO_UDP);
    assert(fd >= 0, "ipv6: socket");
    return @intCast(fd);
}

fn sdk() void {
    network.waitForCleanup();
    const rx = open();
    const tx = open();
    const dest = p.SockAddrIn6.init(group, port, lo);
    assert(udp.multicastAll(rx, false) == 0 and udp.join(rx, group, lo) == 0, "ipv6: join");
    assert(api.bind6(rx, &dest) == 0 and udp.enableInfo(rx) == 0, "ipv6: bind");
    assert(udp.multicastInterface(tx, lo) == 0 and udp.multicastHops(tx, 13) == 0 and udp.multicastLoop(tx, true) == 0, "ipv6: multicast options");
    assert(api.connect6(tx, &dest) == 0, "ipv6: connect");
    var name: p.SockAddrIn6 = undefined;
    assert(api.getpeername6(tx, &name) == 0 and std.meta.eql(name, dest), "ipv6: peer address");
    assert(api.getsockname6(tx, &name) == 0 and name.sin6_addr.isLoopback() and name.portValue() != 0, "ipv6: local address");
    const before = snapshot();
    const data = "ip6\x00\xff";
    assert(udp.send(tx, null, data, .{ .traffic = 31, .source = .{ .ipi6_ifindex = lo } }, 0) == data.len, "ipv6: binary send");
    var rows: [2]native.Udp6Info = undefined;
    assert(cater.native.udp6Info(rows[0..1]) == 1 and cater.native.udp6Info(&rows) == 2, "ipv6: bounded endpoints");
    assert(api.syscall2(native.Sys.udp6_info, 0, 1) == p.negErrno(.EFAULT), "ipv6: endpoints fault");
    const row = if (rows[0].port == port) rows[0] else rows[1];
    assert(row.local.eql(group) and row.scope == lo and row.memberships == 1 and row.queued == 1, "ipv6: queued packet");
    var buf: [16]u8 = undefined;
    var info: udp.Info = .{};
    assert(udp.receive(rx, &buf, &info, p.MSG_DONTWAIT) == data.len and std.mem.eql(u8, buf[0..data.len], data), "ipv6: payload");
    assert(info.hops == 13 and info.traffic == 31 and info.flags == 0 and info.timestamp != null, "ipv6: controls");
    assert(info.peer != null and std.meta.eql(info.peer.?, name) and info.packet != null and info.packet.?.ipi6_ifindex == lo, "ipv6: source");
    assert(info.destination != null and std.meta.eql(info.destination.?, dest), "ipv6: destination");
    assert(api.sendto6(tx, "", 0, &dest) == 0 and api.recvfrom6(rx, &buf, p.MSG_DONTWAIT, &name) == 0, "ipv6: empty datagram");
    assert(udp.leave(rx, group, lo) == 0 and api.sendto6(tx, "lost", 0, null) == 4, "ipv6: leave");
    assert(api.recvfrom6(rx, &buf, p.MSG_DONTWAIT, null) == p.negErrno(.EAGAIN), "ipv6: delivery after leave");
    const after = snapshot();
    assert(after.local == before.local + 3 and after.udp_rx == before.udp_rx + 2 and after.tx == before.tx, "ipv6: local copies");
    assert(api.close(rx) == 0 and api.close(tx) == 0, "ipv6: close");
    network.waitForCleanup();
}

fn probe(comptime name: []const u8) void {
    network.probe("--ipv6-" ++ name, "ipv6 " ++ name ++ " passed\n");
}

fn listenerReady() bool {
    var rows: [native.udp6_capacity]native.Udp6Info = undefined;
    for (0..300) |_| {
        const count = cater.native.udp6Info(&rows);
        assert(count >= 0, "ipv6: listener snapshot");
        for (rows[0..@intCast(count)]) |row| {
            if (row.port == port and row.local.eql(group) and row.scope == lo and row.memberships == 1) return true;
        }
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    return false;
}

fn commands() void {
    const tool = @import("command.zig").tool;
    tool(&.{ "/bin/netinfo", "-6" }, 0, "router fe80:");
    tool(&.{ "/bin/ping", "-6", "localhost" }, 0, "Reply from ::1");
    tool(&.{ "/bin/ping", "1:::2" }, 2, "usage:");
    tool(&.{ "/bin/udp", "-6", "--listen", "--interface", "eth0", "ff02::ca7e%lo", "43126" }, 2, "usage:");
    const listener = network.Listener.start(&.{ "/bin/udp", "-6", "--listen", "--info", "ff02::ca7e%lo", "43126", "1", "5000" });
    assert(listenerReady(), "ipv6: listener");
    tool(&.{ "/bin/netstat", "-6" }, 0, "[ff02::ca7e%lo]:43126");
    tool(&.{ "/bin/udp", "-6", "--send", "--interface", "lo", "--ttl", "7", "--tos", "9", "ff02::ca7e", "43126", "hello" }, 0, "");
    listener.finish("dst=[ff02::ca7e]:43126 ifindex=2 hops=7 tclass=9", "hello");
}

/// Check IPv6 on both subnets and both VirtIO transports.
pub fn run() void {
    configuration();
    cater.io.writeAll(1, passed(180) ++ "IPv6 interface state, duplicate detection, router discovery and local echo\n");
    sdk();
    cater.io.writeAll(1, passed(181) ++ "IPv6 SDK, scoped subscriptions, binary payload and bounded diagnostics\n");
    probe("names");
    cater.io.writeAll(1, passed(182) ++ "IPv6 socket names, address lengths, family errors and v6-only mode\n");
    probe("udp");
    cater.io.writeAll(1, passed(183) ++ "IPv6 UDP loopback, queue pressure, connected errors and shutdown\n");
    probe("controls");
    cater.io.writeAll(1, passed(184) ++ "IPv6 control messages, per-packet overrides, overflow and rollback\n");
    probe("multicast");
    cater.io.writeAll(1, passed(185) ++ "IPv6 multicast filters, zones, port reuse and descriptor lifetime\n");
    probe("batches");
    cater.io.writeAll(1, passed(186) ++ "IPv6 message batches, partial completion, edge events and deadlines\n");
    probe("race");
    cater.io.writeAll(1, passed(187) ++ "IPv6 concurrent clients, four threads and full-queue request ordering\n");
    commands();
    cater.io.writeAll(1, passed(188) ++ "IPv6 commands, listener inspection, received metadata and error reporting\n");
}
