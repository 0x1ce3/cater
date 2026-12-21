//! Userspace IPv4 loopback acceptance. Each service owns its port until
//! the parent has collected it. NIC counters bracket local-only transfers.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const native = cater.abi.native;
const support = @import("test_support.zig");
const network = @import("network_support.zig");
const assert = support.assert;
const tool = support.tool;
const passed = support.passed;
const alias: u32 = 0x7f010203;

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path| {
        support.captureTool(&.{ path, flag }, null, 0, expected, true);
        network.waitForCleanup();
    }
}

fn counters() native.LoopbackInfo {
    var info: native.LoopbackInfo = .{};
    assert(cater.native.loopbackInfo(&info) == 0, "loopback: counters");
    assert(info.packets == info.udp + info.tcp + info.icmp and info.dropped == 0, "loopback: accounting");
    return info;
}

fn ethernet() native.NetInfo {
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0 and info.address != 0, "loopback: Ethernet counters");
    return info;
}

fn localRoutes() void {
    network.waitForCleanup();
    assert(api.syscall1(native.Sys.loopback_info, 0) == p.negErrno(.EFAULT), "loopback: bad output");
    const addr = cater.native.resolve("LOCALHOST.") catch 0;
    assert(addr == native.loopback_address, "loopback: localhost");
    const before = counters();
    const wire = ethernet();
    for ([_]u32{ addr, alias, wire.address, 0x7ffffffe }) |ip|
        assert(cater.native.ping(ip) >= 0, "loopback: echo");
    for ([_]u32{ 0x7f000000, 0x7fffffff }) |ip|
        assert(cater.native.ping(ip) == p.negErrno(.EINVAL), "loopback: reserved address");
    const after = counters();
    assert(after.icmp == before.icmp + 8 and after.bytes == before.bytes + 8 * 36, "loopback: echo accounting");
    assert(wire.tx_frames == ethernet().tx_frames, "loopback: echo reached the NIC");
    tool(&.{ "/bin/ping", "localhost" }, 0, "Reply from 127.0.0.1");
    tool(&.{"/bin/netinfo"}, 0, "127.0.0.1/8  ifindex=2");
    const rc = api.socket(p.AF_INET, p.SOCK_DGRAM, 0);
    assert(rc >= 0, "loopback: socket");
    const fd: i32 = @intCast(rc);
    assert(api.bind(fd, &p.SockAddrIn.init(alias, 0)) == 0, "loopback: UDP source");
    assert(api.connect(fd, &p.SockAddrIn.init(wire.gateway, 2345)) == p.negErrno(.EADDRNOTAVAIL), "loopback: external route");
    assert(api.close(fd) == 0, "loopback: close UDP");
}

fn start(argv: [:null]const ?[*:0]const u8, port: u16, state: native.EndpointState) i32 {
    const pid = api.fork();
    assert(pid >= 0, "loopback: fork");
    if (pid == 0) {
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve(argv[0].?, argv.ptr, &envp);
        api.exitGroup(127);
    }
    _ = network.waitForEndpoint(port, state, 0);
    return @intCast(pid);
}

fn finish(pid: i32) void {
    var status: i32 = -1;
    assert(api.wait4(pid, &status, 0) == pid and status == 0, "loopback: service exit");
    network.waitForCleanup();
}

fn datagrams() void {
    const wire = ethernet();
    const before = counters();
    const pid = start(&.{ "/bin/udpechod", "2468", "4" }, 2468, .udp_bound);
    const data = "a\x00b\xff";
    var buf: [16]u8 = undefined;
    for ([_]u32{ alias, wire.address }) |ip| {
        const got = cater.native.udpExchange(ip, 2468, data, &buf);
        assert(got == data.len and std.mem.eql(u8, buf[0..data.len], data), "loopback: native datagram");
    }
    assert(cater.native.udpExchange(alias, 2468, "", &buf) == 0, "loopback: empty exchange");
    tool(&.{ "/bin/udp", "--info", "127.1.2.3", "2468", "local" }, 0, "ifindex=2 ttl=");
    finish(pid);
    assert(cater.native.udpExchange(alias, 2468, "closed", &buf) == p.negErrno(.ECONNREFUSED), "loopback: closed datagram port");
    assert(counters().udp == before.udp + 9, "loopback: UDP accounting");
    assert(wire.tx_frames == ethernet().tx_frames, "loopback: UDP reached the NIC");
}

fn streams() void {
    const wire = ethernet();
    const before = counters();
    const pid = start(&.{ "/bin/echod", "2469", "2" }, 2469, .listen);
    for ([_]u32{ alias, wire.address }) |ip| {
        const rc = cater.native.tcpConnect(ip, 2469);
        assert(rc >= 0, "loopback: native connect");
        const handle: u32 = @intCast(rc);
        if (ip == alias) {
            tool(&.{"/bin/netstat"}, 0, "127.1.2.3:2469");
            tool(&.{ "/bin/netstat", "-t" }, 0, "127.1.2.3:2469");
        }
        const data = "one\x00two\xff";
        assert(cater.native.tcpWriteAll(handle, data) == data.len, "loopback: native write");
        assert(cater.native.tcpShutdown(handle) == 0, "loopback: native FIN");
        var reply: [16]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const n = cater.native.tcpRead(handle, reply[used..]);
            assert(n >= 0, "loopback: native read");
            if (n == 0) break;
            used += @intCast(n);
            assert(used <= data.len, "loopback: duplicate reply");
        }
        assert(std.mem.eql(u8, reply[0..used], data), "loopback: native reply");
        assert(cater.native.handleClose(handle) == 0, "loopback: native close");
    }
    finish(pid);
    assert(cater.native.tcpConnect(alias, 2469) == p.negErrno(.ECONNREFUSED), "loopback: closed stream port");
    const many = start(&.{ "/bin/echod", "2470", "8" }, 2470, .listen);
    tool(&.{ "/bin/tcp", "--bench", "localhost", "2470", "65539", "8" }, 0, "8 streams, 524312 sent, 524312 verified");
    finish(many);
    assert(counters().tcp > before.tcp, "loopback: TCP accounting");
    assert(wire.tx_frames == ethernet().tx_frames, "loopback: TCP reached the NIC");
}

/// Exercise the local routes on each of the two DHCP subnets.
pub fn run() void {
    localRoutes();
    cater.io.writeAll(1, passed(164) ++ "IPv4 loopback, localhost resolution and hardware counter isolation\n");
    probe("--loopback-udp", "loopback UDP passed\n");
    cater.io.writeAll(1, passed(165) ++ "Local datagrams, connected aliases, peer errors and empty packets\n");
    probe("--loopback-controls", "loopback controls passed\n");
    cater.io.writeAll(1, passed(166) ++ "Loopback packet info, source selection and queue overflow\n");
    probe("--loopback-tcp", "loopback TCP passed\n");
    cater.io.writeAll(1, passed(167) ++ "Local streams, alias listeners, refused connections and resets\n");
    probe("--loopback-pressure", "loopback pressure passed\n");
    cater.io.writeAll(1, passed(168) ++ "Loopback backlog, epoll pressure and deferred FIN\n");
    probe("--loopback-race", "loopback race passed\n");
    cater.io.writeAll(1, passed(169) ++ "Concurrent loopback, interleaved windows and four pthread clients\n");
    datagrams();
    cater.io.writeAll(1, passed(170) ++ "Local UDP echo, native exchanges and wildcard address selection\n");
    streams();
    cater.io.writeAll(1, passed(171) ++ "Local TCP echo, native streams, diagnostics and eight parallel transfers\n");
}
