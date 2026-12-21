//! Userspace IPv4 group acceptance. Wait for the receiver's actual
//! subscription before sending and reap each child before reusing ports.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const udp = cater.udp;
const p = cater.abi.posix;
const native = cater.abi.native;
const support = @import("test_support.zig");
const network = @import("network_support.zig");
const assert = support.assert;
const passed = support.passed;
const group = 0xef010203;
const loop = udp.Interface{ .index = native.loopback_index };
const port = 43123;

fn counters() native.GroupStats {
    var info: native.GroupStats = undefined;
    assert(cater.native.groupStats(&info) == 0, "groups: counters");
    return info;
}

fn open() i32 {
    const rc = api.socket(p.AF_INET, p.SOCK_DGRAM | p.SOCK_CLOEXEC, 0);
    assert(rc >= 0, "groups: socket");
    return @intCast(rc);
}

fn sdk() void {
    network.waitForCleanup();
    const rx = open();
    const tx = open();
    const dest = p.SockAddrIn.init(group, port);
    assert(udp.reuseAddress(rx, true) == 0 and udp.multicastAll(rx, false) == 0, "groups: options");
    assert(udp.join(rx, group, loop) == 0, "groups: pre-bind join");
    assert(api.syscall1(native.Sys.group_stats, 0) == p.negErrno(.EFAULT), "groups: counters fault");
    assert(api.syscall2(native.Sys.udp_groups, 0, 1) == p.negErrno(.EFAULT), "groups: snapshot fault");
    assert(api.syscall2(native.Sys.udp_groups, 0, 0) == 0, "groups: empty snapshot");
    var rows: [2]native.GroupInfo = undefined;
    assert(cater.native.udpGroups(&rows) == 1 and rows[0].local_port == 0, "groups: unbound");
    const row = rows[0];
    assert(row.count == 1 and row.memberships[0].address == group and row.memberships[0].ifindex == loop.index, "groups: subscription");
    assert(row.reuse == 1 and row.all == 0 and row.loop == 1 and row.multicast_ttl == 1, "groups: settings");
    assert(api.bind(rx, &dest) == 0 and udp.enableInfo(rx) == 0, "groups: bind");
    assert(udp.broadcast(tx, true) == 0 and udp.multicastInterface(tx, loop) == 0, "groups: output");
    assert(udp.multicastLoop(tx, true) == 0 and udp.multicastTtl(tx, 0) == 0, "groups: local only");
    const before = counters();
    const data = "a\x00b\xff";
    assert(udp.send(tx, &dest, data, .{ .tos = 0x10 }, 0) == data.len, "groups: binary send");
    var buf: [16]u8 = undefined;
    var info: udp.Info = .{};
    const n = udp.receive(rx, &buf, &info, p.MSG_DONTWAIT);
    assert(n == data.len and std.mem.eql(u8, buf[0..data.len], data), "groups: binary receive");
    assert(info.flags == 0 and info.ttl == 0 and info.tos == 0x10 and info.timestamp != null, "groups: controls");
    assert(info.peer != null and info.peer.?.addressValue() == native.loopback_address, "groups: source");
    assert(info.packet != null and info.packet.?.ipi_ifindex == loop.index, "groups: ifindex");
    assert(info.destination != null and info.destination.?.addressValue() == group and info.destination.?.portValue() == port, "groups: destination");
    assert(cater.native.udpGroups(rows[0..1]) == 1 and cater.native.udpGroups(&rows) == 2, "groups: snapshot bounds");
    const sender = if (rows[0].local_port == port) rows[1] else rows[0];
    assert(sender.output_index == loop.index and sender.broadcast == 1 and sender.multicast_ttl == 0, "groups: sender settings");
    assert(udp.leave(rx, group, loop) == 0 and udp.send(tx, &dest, "", .{}, 0) == 0, "groups: leave");
    assert(api.recv(rx, &buf, p.MSG_DONTWAIT) == p.negErrno(.EAGAIN), "groups: delivery after leave");
    const after = counters();
    assert(after.local == before.local + 2 and after.delivered == before.delivered + 1, "groups: local fanout");
    assert(after.multicast_tx == before.multicast_tx and after.dropped == before.dropped, "groups: no wire traffic");
    assert(api.close(rx) == 0 and api.close(tx) == 0, "groups: close");
    network.waitForCleanup();
    assert(cater.native.udpGroups(&rows) == 0, "groups: stale snapshot");
}

fn listenerReady() bool {
    var rows: [native.udp_capacity]native.GroupInfo = undefined;
    for (0..300) |_| {
        const count = cater.native.udpGroups(&rows);
        assert(count >= 0, "groups: listener snapshot");
        for (rows[0..@intCast(count)]) |row| {
            if (row.local_port == port and row.local_address == group and row.count == 1 and
                row.memberships[0].address == group and row.memberships[0].ifindex == loop.index) return true;
        }
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    return false;
}

fn commands() void {
    const tool = support.tool;
    tool(&.{ "/bin/udp", "--send", "255.255.255.255", "43123", "no" }, 1, "connect failed (-13)");
    tool(&.{ "/bin/udp", "--listen", "--interface", "invalid", "239.1.2.3", "43123" }, 2, "usage:");
    tool(&.{ "/bin/udp", "--send", "--ttl", "256", "239.1.2.3", "43123", "bad" }, 2, "usage:");
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "groups: output");
    const pid = api.fork();
    assert(pid >= 0, "groups: fork");
    if (pid == 0) {
        if (api.dup3(pipe[1], 1, 0) != 1 or api.dup3(pipe[1], 2, 0) != 2) api.exitGroup(126);
        const argv = [_:null]?[*:0]const u8{ "udp", "--listen", "--info", "--interface", "lo", "239.1.2.3", "43123", "1", "5000" };
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve("/bin/udp", &argv, &envp);
        api.exitGroup(127);
    }
    _ = api.close(pipe[1]);
    assert(listenerReady(), "groups: listener");
    tool(&.{ "/bin/netstat", "-g" }, 0, "239.1.2.3 on lo");
    tool(&.{ "/bin/udp", "--send", "--interface", "lo", "--ttl", "7", "239.1.2.3", "43123", "hello" }, 0, "");
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = api.read(pipe[0], buf[len..]);
        assert(n >= 0, "groups: capture");
        if (n == 0) break;
        len += @intCast(n);
    }
    _ = api.close(pipe[0]);
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "groups: listener exit");
    assert(std.mem.indexOf(u8, buf[0..len], "dst=239.1.2.3:43123 ifindex=2 ttl=7") != null and
        std.mem.endsWith(u8, buf[0..len], "hello"), "groups: receiver output");
    network.waitForCleanup();
}

fn probe(comptime name: []const u8) void {
    network.probe("--group-" ++ name, "group " ++ name ++ " passed\n");
}

/// Run the local group suites on both ordinary network test boots.
pub fn run() void {
    sdk();
    cater.io.writeAll(1, passed(172) ++ "UDP memberships, SDK controls and bounded subscriber snapshots\n");
    probe("options");
    cater.io.writeAll(1, passed(173) ++ "Multicast options, membership capacity and bad pointers\n");
    probe("fanout");
    cater.io.writeAll(1, passed(174) ++ "Shared UDP ports, multicast filters and independent queue pressure\n");
    probe("lifetime");
    cater.io.writeAll(1, passed(175) ++ "Membership lifetime, fork and port recycling\n");
    probe("broadcast");
    cater.io.writeAll(1, passed(176) ++ "Broadcast permission, limited and subnet destinations\n");
    probe("race");
    cater.io.writeAll(1, passed(177) ++ "Multicast concurrency, full-size vectors and three readers\n");
    probe("interfaces");
    cater.io.writeAll(1, passed(178) ++ "Group interfaces, TTL zero and packet metadata\n");
    commands();
    cater.io.writeAll(1, passed(179) ++ "UDP group commands, live subscription diagnostics and listener output\n");
}
