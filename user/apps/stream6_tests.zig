//! Userspace TCP and command acceptance for IPv6 and IPv4 coexistence.
//! The parent owns the test port and reaps each child before checking
//! deferred close. All stream fixtures run without crossing the NIC.
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const sdk_api = cater.native;
const native = cater.abi.native;
const support = @import("test_support.zig");
const network = @import("network_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const port = 43127;

fn probe(comptime name: []const u8) void {
    network.probe("--ipv6-" ++ name, "ipv6 " ++ name ++ " passed\n");
}

fn sdk() void {
    network.waitForCleanup();
    assert(api.syscall3(native.Sys.tcp_connect6, 0, port, 0) == p.negErrno(.EFAULT), "tcp6: address fault");
    assert(sdk_api.tcpConnect6(.loopback, 0, 0) == p.negErrno(.EINVAL), "tcp6: zero port");
    assert(sdk_api.tcpConnect6(.loopback, port, 99) == p.negErrno(.EINVAL), "tcp6: unexpected zone");
    const local = cater.Endpoint.init6(.loopback, port, 0);
    const raw = api.socket(local.family(), p.SOCK_STREAM | p.SOCK_CLOEXEC, 0);
    assert(raw >= 0, "tcp6: socket");
    const server: i32 = @intCast(raw);
    assert(local.bind(server) == 0 and api.listen(server, 3) == 0, "tcp6: listen");
    const opened = sdk_api.tcpConnect6(.loopback, port, 0);
    assert(opened >= 0, "tcp6: native stream");
    const handle: u32 = @intCast(opened);
    const dup = sdk_api.handleDup(handle, native.Rights.read | native.Rights.write);
    assert(dup >= 0 and sdk_api.handleClose(handle) == 0, "tcp6: handle lifetime");
    const stream: u32 = @intCast(dup);
    var rows: [4]native.Tcp6Info = undefined;
    assert(sdk_api.tcp6Info(rows[0..1]) == 1 and sdk_api.tcp6Info(&rows) == 3, "tcp6: snapshot capacity");
    assert(api.syscall2(native.Sys.tcp6_info, 0, 1) == p.negErrno(.EFAULT), "tcp6: snapshot copy fault");
    for (rows[0..3]) |row| {
        if (row.state == .listen) {
            assert(row.port == port and row.pending == 1 and row.rx_bytes == 1 and row.tx_bytes == 3, "tcp6: queue depth");
            break;
        }
    } else assert(false, "tcp6: missing listener");
    var peer: p.SockAddrIn6 = undefined;
    const accepted = api.accept6(server, &peer, p.SOCK_CLOEXEC);
    assert(accepted >= 0 and peer.sin6_addr.isLoopback() and peer.portValue() != 0, "tcp6: peer name");
    const client: i32 = @intCast(accepted);
    assert(api.close(server) == 0, "tcp6: accepted stream survives listener close");
    const data = "native\x00to\xffposix";
    assert(sdk_api.tcpWriteAll(stream, data) == data.len, "tcp6: write");
    var buf: [64]u8 = undefined;
    assert(api.read(client, &buf) == data.len and std.mem.eql(u8, buf[0..data.len], data), "tcp6: read");
    tool(&.{ "/bin/netstat", "-6t" }, 0, "[::1]:43127");
    assert(sdk_api.tcp6Info(&rows) == 2, "tcp6: connected rows");
    for (rows[0..2]) |row| {
        assert(row.state == .established and row.local.isLoopback() and row.peer.isLoopback(), "tcp6: connected tuple");
        if (row.port == port) {
            assert(row.received == data.len and row.peer_port == peer.portValue(), "tcp6: receive stats");
        } else assert(row.acked == data.len and row.peer_port == port and row.peak_flight >= data.len, "tcp6: send stats");
    }
    assert(sdk_api.tcpShutdown(stream) == 0 and api.read(client, &buf) == 0, "tcp6: native EOF");
    assert(api.write(client, data) == data.len and api.shutdown(client, p.SHUT_WR) == 0, "tcp6: reply after FIN");
    assert(sdk_api.tcpRead(stream, &buf) == data.len and std.mem.eql(u8, buf[0..data.len], data), "tcp6: reverse read");
    assert(sdk_api.tcpRead(stream, &buf) == 0 and sdk_api.handleClose(stream) == 0 and api.close(client) == 0, "tcp6: EOF and close");
    network.waitForCleanup();
    tool(&.{ "/bin/netstat", "-6", "-t" }, 0, "No active IPv6 TCP connections");
}

fn waitReady(datagram: bool) void {
    for (0..300) |_| {
        if (datagram) {
            var rows: [native.udp6_capacity]native.Udp6Info = undefined;
            const count = sdk_api.udp6Info(&rows);
            assert(count >= 0, "tcp6: datagram snapshot");
            for (rows[0..@intCast(count)]) |row| if (row.port == port) return;
        } else {
            var rows: [native.tcp6_capacity]native.Tcp6Info = undefined;
            const count = sdk_api.tcp6Info(&rows);
            assert(count >= 0, "tcp6: listener snapshot");
            for (rows[0..@intCast(count)]) |row| if (row.port == port and row.state == .listen) return;
        }
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    assert(false, "tcp6: server start");
}

fn commands() void {
    tool(&.{ "/bin/nslookup", "-6", "LOCALHOST." }, 0, "LOCALHOST.  ::1\n");
    tool(&.{ "/bin/nslookup", "localhost" }, 0, "localhost  127.0.0.1\n");
    tool(&.{ "/bin/nslookup", "-6", "localhost", "::zz" }, 2, "usage:");
    tool(&.{ "/bin/httpget", "http://[::1]:0/" }, 2, "usage:");
    tool(&.{ "/bin/httpget", "http://[::1]:43127/test" }, 1, "connection refused");
    network.waitForCleanup();
    const loop = network.Listener.start(&.{ "/bin/echod", "-6", "43127", "4" });
    waitReady(false);
    tool(&.{ "/bin/netstat", "-6", "-t" }, 0, "[::]:43127");
    tool(&.{ "/bin/tcp", "-6", "--bench", "localhost", "43127", "65539", "4" }, 0, "4 streams, 262156 sent, 262156 verified");
    loop.finish("[::]:43127", "(epoll)\n");
    const fork = network.Listener.start(&.{ "/bin/echod", "-6", "--fork", "43127", "2" });
    waitReady(false);
    const binary = "binary\x00\xff\n";
    support.captureTool(&.{ "/bin/tcp", "::1", "43127", "-" }, binary, 0, binary, true);
    tool(&.{ "/bin/tcp", "-6", "localhost", "43127" }, 0, "");
    fork.finish("[::]:43127", "(fork)\n");
    const udp = network.Listener.start(&.{ "/bin/udpechod", "-6", "43127", "2" });
    waitReady(true);
    tool(&.{ "/bin/udp", "-6", "--info", "localhost.", "43127", "test" }, 0, "ifindex=2");
    tool(&.{ "/bin/udp", "-6", "::1", "43127", "" }, 0, "");
    udp.finish("udpechod:", "[::]:43127\n");
}

fn multiplex() void {
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "tcp6: control pipe");
    const mux = network.Listener.startWithInput(&.{ "/bin/muxd", "--dual", "43127", "43127" }, pipe[0]);
    _ = api.close(pipe[0]);
    waitReady(false);
    waitReady(true);
    _ = network.waitForEndpoint(port, .listen, 0);
    _ = network.waitForEndpoint(port, .udp_bound, 0);
    // Keep a client of each family active while both UDP endpoints reply.
    const raw4 = sdk_api.tcpConnect(0x7f010203, port);
    const raw6 = sdk_api.tcpConnect6(.loopback, port, 0);
    assert(raw4 >= 0 and raw6 >= 0, "tcp6: mux connections");
    const handles = [_]u32{ @intCast(raw4), @intCast(raw6) };
    for (handles, 0..) |h, i| {
        const byte: u8 = @intCast(i + 20);
        assert(sdk_api.tcpWriteAll(h, &.{byte}) == 1, "tcp6: multiplex write");
    }
    tool(&.{ "/bin/udp", "-6", "::1", "43127", "over6" }, 0, "over6");
    tool(&.{ "/bin/udp", "127.1.2.3", "43127", "over4" }, 0, "over4");
    for (handles, 0..) |h, i| {
        var buf: [4]u8 = undefined;
        assert(sdk_api.tcpRead(h, &buf) == 1 and buf[0] == i + 20, "tcp6: cross-family reply");
    }
    assert(api.write(pipe[1], "q") == 1 and api.close(pipe[1]) == 0, "tcp6: drain mux");
    for (handles) |h| {
        var buf: [4]u8 = undefined;
        assert(sdk_api.tcpShutdown(h) == 0 and sdk_api.tcpRead(h, &buf) == 0, "tcp6: drain active client");
        assert(sdk_api.handleClose(h) == 0, "tcp6: release active client");
    }
    mux.finish("muxd: streams=2 datagrams=2 ", "\n");
}

/// Run after IPv6 datagram and multicast checks on both subnets.
pub fn run() void {
    sdk();
    cater.io.writeAll(1, passed(189) ++ "IPv6 native streams, handle lifetime, listener queues and TCP snapshots\n");
    probe("streams");
    cater.io.writeAll(1, passed(190) ++ "IPv6 TCP handshake, byte streams, short addresses and shutdown\n");
    probe("dual");
    cater.io.writeAll(1, passed(191) ++ "Dual family socket isolation, shared ports and transport separation\n");
    probe("stream-errors");
    cater.io.writeAll(1, passed(192) ++ "IPv6 stream errors, refused connections, reset and invalid addresses\n");
    probe("flow");
    cater.io.writeAll(1, passed(193) ++ "IPv6 flow control, partial writes, nonblocking events and receive windows\n");
    probe("parallel");
    cater.io.writeAll(1, passed(194) ++ "IPv6 parallel streams, simultaneous bidirectional transfers and cleanup\n");
    commands();
    cater.io.writeAll(1, passed(195) ++ "IPv6 clients and servers, DNS, brackets, benchmark and forked echo\n");
    multiplex();
    cater.io.writeAll(1, passed(196) ++ "Dual family echo service, TCP and UDP on one port and graceful drain\n");
}
