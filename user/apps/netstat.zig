//! Userspace TCP and UDP diagnostics. Formatting uses a private snapshot
//! so concurrent connections and close operations cannot change the rows.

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
    if (n == 0) cater.io.writeAll(1, "No active TCP connections\n");
    return 0;
}

/// Lists local and remote endpoints with queued bytes and transport state.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "-t")) return transport();
    if (args.len != 1) {
        cater.io.eprint("usage: netstat [-t]\n", .{});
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
