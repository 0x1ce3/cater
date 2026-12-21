//! Userspace Internet and local socket diagnostics. Formatting uses a private
//! snapshot per page so concurrent opens and closes cannot change its rows.

const std = @import("std");
const cater = @import("cater");
const native = cater.abi.native;

fn endpoint(buf: *[21]u8, address: u32, port: u16) []const u8 {
    var ip: [15]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}:{d}", .{ cater.ipv4.format(address, &ip), port }) catch unreachable;
}

fn stateName(state: native.EndpointState) []const u8 {
    return switch (state) {
        .resolving => "ARP",
        .syn_sent => "SYN_SENT",
        .established => "ESTABLISHED",
        .close_wait => "CLOSE_WAIT",
        .fin_wait_1 => "FIN_WAIT1",
        .fin_wait_2 => "FIN_WAIT2",
        .closing => "CLOSING",
        .closed => "CLOSED",
        .failed => "FAILED",
        .udp_bound => "BOUND",
        .udp_connected => "CONNECTED",
        .listen => "LISTEN",
        .syn_received => "SYN_RECV",
    };
}

fn transport() u8 {
    var stats: [native.tcp_capacity]native.TcpStats = undefined;
    const n = cater.native.tcpStats(&stats);
    if (n < 0) {
        cater.io.eprint("netstat: cannot read TCP statistics ({d})\n", .{n});
        return 1;
    }
    for (stats[0..@intCast(n)]) |stat| {
        const row = stat.endpoint;
        var local: [21]u8 = undefined;
        var peer: [21]u8 = undefined;
        cater.io.print("{s} -> {s} {s}\n", .{
            endpoint(&local, row.local_address, row.local_port),
            endpoint(&peer, row.remote_address, row.remote_port),
            stateName(row.state),
        });
        metrics(stat);
    }
    if (n == 0) cater.io.writeAll(1, "No active TCP connections\n");
    return 0;
}

fn metrics(stat: anytype) void {
    const row = if (@TypeOf(stat) == native.TcpStats) stat.endpoint else stat;
    cater.io.print("  MSS={d} cwnd={d} ssthresh={d} peer={d} local={d} flight={d} peak={d}\n", .{
        stat.peer_mss, stat.cwnd, stat.threshold, row.peer_window, stat.receive_window, row.tx_bytes, stat.peak_flight,
    });
    cater.io.print("  acked={d} received={d} ready={d} sparse={d} reordered={d}\n", .{
        stat.acked, stat.received, row.rx_bytes, stat.sparse, stat.reordered,
    });
    cater.io.print("  srtt={d}us rto={d}us retransmits={d} probes={d}\n", .{
        stat.srtt_us, stat.rto_us, stat.retransmits, stat.probes,
    });
}

fn localSockets() u8 {
    const p = cater.abi.posix;
    var rows: [native.local_page_size]native.LocalSocketInfo = undefined;
    var after: u64 = 0;
    cater.io.writeAll(1, "ID   Type       State         Peer  PID Queue  Bytes Files Shut Name\n");
    while (true) {
        const count = cater.native.localSockets(&rows, after);
        if (count < 0) {
            cater.io.eprint("netstat: cannot read local sockets ({d})\n", .{count});
            return 1;
        }
        for (rows[0..@intCast(count)]) |*row| {
            const kind: []const u8 = switch (row.kind) {
                p.SOCK_STREAM => "stream",
                p.SOCK_SEQPACKET => "seqpacket",
                p.SOCK_DGRAM => "dgram",
                else => "?",
            };
            const closed: []const u8 = switch (row.shutdown) {
                1 => "R-",
                2 => "-W",
                3 => "RW",
                else => "--",
            };
            var buf: [432]u8 = undefined;
            cater.io.print("{d:<4} {s:<10} {s:<12} {d:>5} {d:>4} {d:>2}/{d:<2} {d:>5} {d:>5} {s:>4} ", .{
                row.id, kind, @tagName(row.state), row.peer_id, @as(u32, @intCast(row.peer_pid)), row.queued, row.capacity, row.bytes, row.files, closed,
            });
            cater.io.print("{s}\n", .{row.displayName(&buf)});
            after = row.id;
        }
        if (count < rows.len) break;
    }
    if (after == 0) cater.io.writeAll(1, "No local sockets\n");
    return 0;
}

fn interfaceName(index: i32) []const u8 {
    if (index <= 0) return "auto";
    return cater.abi.net_link.name(@intCast(index)) orelse "unknown";
}

fn groups() u8 {
    var records: [native.udp_capacity]native.GroupInfo = undefined;
    const count = cater.native.udpGroups(&records);
    var stats: native.GroupStats = .{};
    if (count < 0 or cater.native.groupStats(&stats) < 0) {
        cater.io.eprint("netstat: cannot read IPv4 group statistics\n", .{});
        return 1;
    }
    cater.io.print("Broadcast TX {d} RX {d}  Multicast TX {d} RX {d}\n", .{
        stats.broadcast_tx, stats.broadcast_rx, stats.multicast_tx, stats.multicast_rx,
    });
    cater.io.print("Local copies {d}  Delivered {d}  Drops {d}  IGMP queries {d} reports {d} leaves {d}\n", .{
        stats.local, stats.delivered, stats.dropped, stats.queries, stats.reports, stats.leaves,
    });
    cater.io.writeAll(1, "Local address         Output TTL Loop All Reuse Broadcast Memberships\n");
    for (records[0..@intCast(count)]) |record| {
        var addr: [21]u8 = undefined;
        cater.io.print("{s:<21} {s:<6} {d:>3} {d:>4} {d:>3} {d:>5} {d:>9} {d}\n", .{
            endpoint(&addr, record.local_address, record.local_port), interfaceName(record.output_index),
            record.multicast_ttl,                                     record.loop,
            record.all,                                               record.reuse,
            record.broadcast,                                         record.count,
        });
        for (record.memberships[0..record.count]) |item| {
            var buf: [15]u8 = undefined;
            cater.io.print("  {s} on {s}\n", .{ cater.ipv4.format(item.address, &buf), interfaceName(item.ifindex) });
        }
    }
    return 0;
}

/// Lists local and remote endpoints with queued bytes and transport state.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "-t")) return transport();
    if (args.len == 2 and std.mem.eql(u8, args[1], "-x")) return localSockets();
    if (args.len == 2 and std.mem.eql(u8, args[1], "-6")) {
        const streams = tcp6(false);
        if (streams != 0) return streams;
        return ipv6();
    }
    if ((args.len == 2 and (std.mem.eql(u8, args[1], "-6t") or std.mem.eql(u8, args[1], "-t6"))) or
        (args.len == 3 and ((std.mem.eql(u8, args[1], "-6") and std.mem.eql(u8, args[2], "-t")) or
            (std.mem.eql(u8, args[1], "-t") and std.mem.eql(u8, args[2], "-6"))))) return tcp6(true);
    if (args.len == 2 and std.mem.eql(u8, args[1], "-g")) return groups();
    if (args.len != 1) {
        cater.io.eprint("usage: netstat [-t|-x|-g|-6 [-t]]\n", .{});
        return 2;
    }
    var records: [native.endpoint_capacity]native.EndpointInfo = undefined;
    const n = cater.native.netEndpoints(&records);
    if (n < 0) {
        cater.io.eprint("netstat: cannot read endpoints ({d})\n", .{n});
        return 1;
    }
    cater.io.writeAll(1, "Proto Recv-Q Send-Q Local address         Remote address        State       Drops\n");
    for (records[0..@intCast(n)]) |row| {
        var local: [21]u8 = undefined;
        var peer: [21]u8 = undefined;
        const udp = row.state == .udp_bound or row.state == .udp_connected;
        cater.io.print("{s}   {d:>6} {d:>6} {s:<21} {s:<21} {s:<11} {d:>5}\n", .{
            if (udp) @as([]const u8, "udp") else "tcp",          row.rx_bytes,                                                                                                         row.tx_bytes,
            endpoint(&local, row.local_address, row.local_port), if (row.state == .udp_bound or row.state == .listen) "*:*" else endpoint(&peer, row.remote_address, row.remote_port), stateName(row.state),
            row.udp_drops,
        });
    }
    if (n == 0) cater.io.writeAll(1, "No active sockets\n");
    return 0;
}

fn endpoint6(buf: *[64]u8, address: cater.abi.ipv6.Address, scope: u32, port: u16) []const u8 {
    var literal: [39]u8 = undefined;
    const text = cater.ipv6.format(address, &literal);
    if (scope != 0) return std.fmt.bufPrint(buf, "[{s}%{s}]:{d}", .{ text, interfaceName(@intCast(scope)), port }) catch unreachable;
    return std.fmt.bufPrint(buf, "[{s}]:{d}", .{ text, port }) catch unreachable;
}

fn tcp6(details: bool) u8 {
    var rows: [native.tcp6_capacity]native.Tcp6Info = undefined;
    const count = cater.native.tcp6Info(&rows);
    if (count < 0) {
        cater.io.eprint("netstat: cannot read IPv6 streams ({d})\n", .{count});
        return 1;
    }
    if (count == 0) {
        if (details) cater.io.writeAll(1, "No active IPv6 TCP connections\n");
        return 0;
    }
    cater.io.writeAll(1, "Proto Recv-Q Send-Q State        Local address    Remote address\n");
    for (rows[0..@intCast(count)]) |row| {
        var local: [64]u8 = undefined;
        var peer: [64]u8 = undefined;
        const src = endpoint6(&local, row.local, if (row.local.isLinkLocal()) row.ifindex else 0, row.port);
        const dst = if (row.state == .listen) "*:*" else endpoint6(&peer, row.peer, if (row.peer.isLinkLocal()) row.ifindex else 0, row.peer_port);
        const state = if (row.state == .resolving) "NDP" else stateName(row.state);
        cater.io.print("tcp6  {d:>6} {d:>6} {s:<12} {s}  {s}\n", .{ row.rx_bytes, row.tx_bytes, state, src, dst });
        if (!details) continue;
        if (row.ifindex != 0) cater.io.print("  interface={s}\n", .{interfaceName(row.ifindex)});
        if (row.state == .listen) {
            cater.io.print("  pending={d} ready={d} backlog={d}\n", .{ row.pending, row.rx_bytes, row.tx_bytes });
            continue;
        }
        metrics(row);
    }
    return 0;
}

fn ipv6() u8 {
    var rows: [native.udp6_capacity]native.Udp6Info = undefined;
    const count = cater.native.udp6Info(&rows);
    if (count < 0) {
        cater.io.eprint("netstat: cannot read IPv6 endpoints ({d})\n", .{count});
        return 1;
    }
    cater.io.writeAll(1, "Proto Packets Drops Groups Local address    Remote address\n");
    for (rows[0..@intCast(count)]) |row| {
        var local: [64]u8 = undefined;
        var peer: [64]u8 = undefined;
        cater.io.print("udp6  {d:>7} {d:>5} {d:>6} {s}  {s}\n", .{
            row.queued,                                        row.drops,                                                                                    row.memberships,
            endpoint6(&local, row.local, row.scope, row.port), if (row.peer_port == 0) "*:*" else endpoint6(&peer, row.peer, row.peer_scope, row.peer_port),
        });
    }
    return 0;
}
