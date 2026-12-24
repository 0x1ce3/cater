//! U-mode UDP integration checks. PID 1 runs these serially and owns child cleanup.

const harness = @import("command.zig");
const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const native = cater.abi.native;
const support = @import("support.zig");
const passed = support.passed;
const assert = support.assert;
const ro_sentinel = support.ro_sentinel;
const tool = harness.tool;
const network = @import("network.zig");
const showNetstat = network.showNetstat;
const waitForCleanup = network.waitForCleanup;
const waitUdp = network.waitForEndpoint;

const udp_query = "\x20\x01\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x05cater\x04test\x00\x00\x01\x00\x01";
const dns_size = udp_query.len + 16;

fn checkDatagramErrors(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const raw: u64 = @intCast(fd);
    var buf: [8]u8 = undefined;
    var local: posix.SockAddrIn = undefined;
    assert(api.socket(posix.AF_INET, posix.SOCK_DGRAM, posix.IPPROTO_TCP) == neg(.EPROTONOSUPPORT), "suite13: wrong protocol");
    assert(api.bind(0, peer) == neg(.ENOTSOCK), "suite13: bind on console");
    assert(api.bind(-1, peer) == neg(.EBADF), "suite13: bind closed descriptor");
    assert(api.bind(fd, peer) == neg(.EADDRNOTAVAIL), "suite13: nonlocal address");
    assert(api.bind(fd, &posix.SockAddrIn.init(0, 68)) == neg(.EADDRINUSE), "suite13: DHCP port");
    assert(api.syscall3(posix.Sys.bind, raw, 0, 16) == neg(.EFAULT), "suite13: invalid bind pointer");
    assert(api.syscall3(posix.Sys.bind, raw, @intFromPtr(peer), 15) == neg(.EINVAL), "suite13: short address");
    assert(api.getsockname(fd, &local) == 0 and local.portValue() == 0 and local.addressValue() == 0, "suite13: unbound local address");
    assert(api.connect(fd, &posix.SockAddrIn.init(peer.addressValue(), 0)) == neg(.EINVAL), "suite13: invalid UDP peer");
    assert(api.shutdown(fd, posix.SHUT_WR) == neg(.ENOTCONN), "suite13: datagram shutdown");
    assert(api.write(fd, "x") == neg(.EDESTADDRREQ), "suite13: missing destination");
    assert(api.sendto(fd, "x", posix.MSG_PEEK, peer) == neg(.EOPNOTSUPP), "suite13: send flags");
    assert(api.recvfrom(fd, &buf, 0x800, null) == neg(.EOPNOTSUPP), "suite13: receive flags");
    assert(api.syscall6(posix.Sys.sendto, raw, 0, 1, 0, @intFromPtr(peer), 16) == neg(.EFAULT), "suite13: invalid payload");
    assert(api.syscall6(posix.Sys.sendto, raw, 0, 1473, 0, @intFromPtr(peer), 16) == neg(.EMSGSIZE), "suite13: oversize datagram");
}

fn checkDatagramQueue(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const raw: u64 = @intCast(fd);
    var buf: [128]u8 = @splat(0xaa);
    var source: posix.SockAddrIn = undefined;
    var second = udp_query.*;
    second[1] = 2;
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: empty queue");
    assert(api.sendto(fd, udp_query, 0, peer) == udp_query.len, "suite13: first query");
    assert(api.sendto(fd, &second, 0, peer) == second.len, "suite13: second query");
    // The native exchange must receive its own reply while two are queued.
    assert(cater.native.udpExchange(peer.addressValue(), peer.portValue(), udp_query, &buf) == dns_size, "suite13: native coexistence");
    assert(api.recvfrom(fd, buf[0..2], posix.MSG_PEEK | posix.MSG_TRUNC, &source) == dns_size, "suite13: peek length");
    assert(source.sin_family == posix.AF_INET and source.sin_addr == peer.sin_addr and source.sin_port == peer.sin_port, "suite13: source address");
    assert(buf[0] == 0x20 and buf[1] == 1, "suite13: first ID");
    assert(api.syscall6(posix.Sys.recvfrom, raw, 0, 4, 0, 0, 0) == posix.negErrno(.EFAULT), "suite13: payload fault");
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 1, 0, @intFromPtr(&source), 0) == posix.negErrno(.EFAULT), "suite13: length fault");
    var len: u32 = 4;
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 1, 0, @intFromPtr(ro_sentinel.ptr), @intFromPtr(&len)) == posix.negErrno(.EFAULT), "suite13: source fault");
    source = posix.SockAddrIn.init(0x11223344, 0);
    buf[3] = 0xaa;
    assert(api.syscall6(posix.Sys.recvfrom, raw, @intFromPtr(&buf), 3, 0, @intFromPtr(&source), @intFromPtr(&len)) == 3, "suite13: prefix");
    assert(buf[1] == 1 and buf[2] == 0x81 and buf[3] == 0xaa, "suite13: prefix bounds");
    assert(len == 16 and source.sin_port == peer.sin_port and source.addressValue() == 0x11223344, "suite13: short source buffer");
    assert(api.read(fd, &buf) == dns_size and buf[1] == 2 and mem.eql(u8, buf[dns_size - 4 .. dns_size], "\xc0\x00\x02\x11"), "suite13: packet boundaries");
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: truncated tail");
}

fn checkDatagramSizes(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    var payload: [native.udp_max_payload]u8 = @splat(0x5a);
    assert(api.sendto(fd, &payload, 0, peer) == payload.len, "suite13: maximum datagram");
    @memset(&payload, 0);
    assert(api.recvfrom(fd, &payload, 0, null) == payload.len and mem.allEqual(u8, &payload, 0x5a), "suite13: maximum reply");
    assert(api.sendto(fd, "", 0, peer) == 0, "suite13: empty datagram");
    assert(api.recvfrom(fd, &payload, 0, null) == 0, "suite13: empty reply");
    assert(api.sendto(fd, udp_query, 0, peer) == udp_query.len, "suite13: send after empty datagram");
    assert(api.recvfrom(fd, payload[0..0], posix.MSG_TRUNC, null) == dns_size, "suite13: zero capacity");
    assert(api.recvfrom(fd, &payload, posix.MSG_DONTWAIT, null) == posix.negErrno(.EAGAIN), "suite13: zero capacity consumption");
}

/// Exercise datagrams.
pub fn checkDatagrams() void {
    const api = cater.posix;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "suite13: missing interface");
    const peer = posix.SockAddrIn.init(info.gateway, 53535);
    const local = posix.SockAddrIn.init(info.address, 41020);
    const wildcard = posix.SockAddrIn.init(posix.INADDR_ANY, 41020);
    const fd = network.openUdp(0);
    checkDatagramErrors(fd, &peer);
    assert(api.bind(fd, &local) == 0, "suite13: bind");
    assert(api.bind(fd, &local) == posix.negErrno(.EINVAL), "suite13: rebind");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.close(fd) == 0, "suite13: duplicate");
    const other = network.openUdp(posix.IPPROTO_UDP);
    assert(api.bind(other, &wildcard) == posix.negErrno(.EADDRINUSE), "suite13: port still pinned");
    var actual: posix.SockAddrIn = undefined;
    assert(api.getsockname(alias, &actual) == 0 and actual.sin_addr == local.sin_addr and actual.sin_port == local.sin_port, "suite13: local endpoint");
    checkDatagramQueue(alias, &peer);
    assert(api.close(alias) == 0 and api.bind(other, &wildcard) == 0, "suite13: reuse after last close");
    const automatic = network.openUdp(0);
    assert(api.sendto(automatic, udp_query, 0, &peer) == udp_query.len, "suite13: implicit bind");
    assert(api.getsockname(automatic, &actual) == 0 and actual.portValue() >= 49152, "suite13: ephemeral port");
    checkDatagramSizes(other, &peer);
    var reply: [64]u8 = undefined;
    assert(api.recvfrom(automatic, &reply, 0, null) == dns_size and reply[1] == 1, "suite13: independent queues");
    assert(api.close(automatic) == 0 and api.close(other) == 0, "suite13: cleanup");
    const dynamic = network.openUdp(0);
    assert(api.bind(dynamic, &posix.SockAddrIn.init(0, 0)) == 0 and api.getsockname(dynamic, &actual) == 0 and actual.portValue() >= 49152, "suite13: bind port zero");
    assert(api.close(dynamic) == 0, "suite13: ephemeral cleanup");

    // Descriptor capacity exceeds endpoint capacity. A failed bind must
    // leave the file unbound, and a final close must make room immediately.
    var sockets: [16]i32 = undefined;
    const any = posix.SockAddrIn.init(0, 0);
    for (&sockets) |*slot| {
        slot.* = network.openUdp(0);
        assert(api.bind(slot.*, &any) == 0, "suite13: allocate endpoint");
    }
    const extra = network.openUdp(0);
    assert(api.bind(extra, &any) == posix.negErrno(.ENOBUFS), "suite13: endpoint limit");
    assert(api.close(sockets[0]) == 0 and api.bind(extra, &any) == 0, "suite13: endpoint recovery");
    for (sockets[1..]) |slot| assert(api.close(slot) == 0, "suite13: release endpoint");
    assert(api.close(extra) == 0, "suite13: release extra");
    cater.io.writeAll(1, passed(13) ++ "UDP sockets (bind, datagrams, truncation and port reuse)\n");
}

/// Exercise peers.
pub fn checkPeers() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const dns = network.tcpFixture();
    const echo = network.udpFixture();
    const fd = network.openUdp(0);
    var addr: posix.SockAddrIn = undefined;
    var buf: [128]u8 = undefined;
    assert(api.disconnect(fd) == 0 and api.getsockname(fd, &addr) == 0 and addr.sin_port == 0, "suite21: unbound disconnect");
    assert(api.connect(fd, &posix.SockAddrIn.init(0xffffffff, 5555)) == neg(.EACCES), "suite21: broadcast");
    assert(api.getsockname(fd, &addr) == 0 and addr.sin_port == 0, "suite21: failed connect auto-bound");
    assert(api.connect(fd, &dns) == 0, "suite21: default peer");
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0 and api.getsockname(fd, &addr) == 0 and addr.addressValue() == info.address, "suite21: source selection");
    const port = addr.portValue();
    assert(port >= 49152, "suite21: automatic port");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.getpeername(alias, &addr) == 0 and addr.sin_port == dns.sin_port and addr.sin_addr == dns.sin_addr, "suite21: peer alias");
    assert(api.connect(alias, &posix.SockAddrIn.init(info.gateway, 0)) == neg(.EINVAL), "suite21: invalid reconnect");
    assert(api.sendto(alias, "foreign", 0, &echo) == 7, "suite21: override");
    const row = waitUdp(port, .udp_connected, 1);
    assert(row.rx_packets == 0 and row.remote_address == info.gateway and row.remote_port == 53535, "suite21: sender filter");
    showNetstat();
    assert(api.recvfrom(fd, &buf, posix.MSG_DONTWAIT, null) == neg(.EAGAIN), "suite21: filtered packet queued");
    assert(api.write(fd, udp_query) == udp_query.len and api.read(alias, &buf) == dns_size, "suite21: default unaffected");
    assert(api.sendto(fd, udp_query, 0, null) == udp_query.len and network.waitReady(alias, posix.POLLIN) == posix.POLLIN, "suite21: queued before change");
    const pid = api.fork();
    assert(pid >= 0, "suite21: fork");
    if (pid == 0) {
        if (api.connect(alias, &echo) != 0) api.exitGroup(1);
        api.exitGroup(0);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite21: peer change");
    assert(api.getpeername(fd, &addr) == 0 and addr.sin_port == echo.sin_port, "suite21: fork peer");
    assert(api.fcntl(alias, posix.F_SETFL, posix.O_NONBLOCK) == 0 and api.read(fd, &buf) == neg(.EAGAIN), "suite21: stale packet");
    assert(api.write(fd, "next") == 4 and network.waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite21: new peer");
    assert(api.read(alias, &buf) == 4 and mem.eql(u8, buf[0..4], "next"), "suite21: echo");
    assert(api.disconnect(alias) == 0 and api.getpeername(fd, &addr) == neg(.ENOTCONN), "suite21: disconnect");
    assert(api.getsockname(fd, &addr) == 0 and addr.portValue() == port and addr.addressValue() == 0, "suite21: restore wildcard");
    assert(api.write(fd, "x") == neg(.EDESTADDRREQ), "suite21: missing peer");
    assert(api.sendto(fd, "any", 0, &echo) == 3 and network.waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite21: explicit send");
    assert(api.recvfrom(fd, &buf, 0, &addr) == 3 and addr.sin_port == echo.sin_port, "suite21: unfiltered");
    assert(api.close(alias) == 0 and api.close(fd) == 0, "suite21: cleanup");
    const server = network.openUdp(0);
    const explicit = posix.SockAddrIn.init(info.address, port);
    assert(api.bind(server, &explicit) == 0 and api.connect(server, &echo) == 0, "suite21: bind before connect");
    assert(api.write(server, "end") == 3 and network.waitReady(server, posix.POLLIN) == posix.POLLIN, "suite21: queue at shutdown");
    assert(api.shutdown(server, posix.SHUT_WR) == 0 and api.write(server, "x") == neg(.EPIPE), "suite21: closed writer");
    assert(api.shutdown(server, posix.SHUT_RD) == 0 and api.read(server, &buf) == 3 and api.read(server, &buf) == 0, "suite21: drain then EOF");
    assert(network.waitReady(server, posix.POLLIN | posix.POLLOUT) == posix.POLLIN | posix.POLLHUP, "suite21: shutdown state");
    assert(api.disconnect(server) == 0 and api.getsockname(server, &addr) == 0 and addr.sin_addr == explicit.sin_addr and addr.sin_port == explicit.sin_port, "suite21: preserve explicit bind");
    assert(api.close(server) == 0, "suite21: close explicit socket");
    waitForCleanup();
    cater.io.writeAll(1, passed(21) ++ "Connected UDP (filter, switch, disconnect, fork and shutdown)\n");
}

/// Exercise messages.
pub fn checkMessages() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const peer = network.udpFixture();
    const fd = network.openUdp(0);
    var addr: posix.SockAddrIn = undefined;
    const src = [_]posix.IoVec{ posix.IoVec.input("abc"), .{}, posix.IoVec.input("def\x00g") };
    var msg = posix.MsgHdr.init(&src);
    assert(api.sendmsg(fd, &msg, 0) == neg(.EDESTADDRREQ), "suite22: no peer");
    msg.msg_name = @intFromPtr(&peer);
    msg.msg_namelen = @sizeOf(posix.SockAddrIn);
    assert(api.sendmsg(fd, &msg, 0) == 8, "suite22: explicit sendmsg");
    var first: [2]u8 = undefined;
    var last: [8]u8 = undefined;
    var dst = [_]posix.IoVec{ posix.IoVec.output(&first), .{}, .{ .iov_len = 2 } };
    var out = posix.MsgHdr.init(&dst);
    out.msg_name = @intFromPtr(&addr);
    out.msg_namelen = 16;
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite22: fault in final vector");
    dst[2] = posix.IoVec.output(last[0..2]);
    out.msg_name = @intFromPtr(ro_sentinel.ptr);
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite22: source fault");
    out.msg_name = @intFromPtr(&addr);
    out.msg_namelen = 4;
    assert(api.recvmsg(fd, &out, posix.MSG_PEEK | posix.MSG_TRUNC) == 8, "suite22: peek full length");
    assert(out.msg_flags == posix.MSG_TRUNC and out.msg_namelen == 16 and addr.sin_port == peer.sin_port, "suite22: output lengths");
    assert(api.recvmsg(fd, &out, 0) == 4 and out.msg_flags == posix.MSG_TRUNC, "suite22: truncated count");
    assert(mem.eql(u8, &first, "ab") and mem.eql(u8, last[0..2], "cd") and addr.sin_addr == peer.sin_addr, "suite22: vector contents");
    assert(api.recvmsg(fd, &out, posix.MSG_DONTWAIT) == neg(.EAGAIN), "suite22: one message");
    assert(api.connect(fd, &peer) == 0 and api.writev(fd, &src) == 8, "suite22: writev");
    dst[2] = posix.IoVec.output(&last);
    assert(api.readv(fd, &dst) == 8 and mem.eql(u8, last[0..6], "cdef\x00g"), "suite22: atomic readv");
    const bad = [_]posix.IoVec{ src[0], .{ .iov_len = 1 } };
    assert(api.writev(fd, &bad) == neg(.EFAULT), "suite22: no send on source fault");
    const huge = [_]posix.IoVec{ src[0], .{ .iov_len = native.udp_max_payload } };
    assert(api.writev(fd, &huge) == neg(.EMSGSIZE), "suite22: aggregate size limit");
    msg.msg_controllen = 8;
    assert(api.sendmsg(fd, &msg, 0) == neg(.EFAULT), "suite22: invalid ancillary pointer");
    msg = .{ .msg_iovlen = 65 };
    assert(api.sendmsg(fd, &msg, 0) == neg(.EMSGSIZE), "suite22: vector limit");
    assert(api.syscall3(posix.Sys.readv, @intCast(fd), 0, 65) == neg(.EINVAL), "suite22: readv limit");
    assert(api.syscall3(posix.Sys.recvmsg, @intCast(fd), 0, 0) == neg(.EFAULT), "suite22: header fault");
    msg = .{};
    assert(api.sendmsg(fd, &msg, 0) == 0 and api.recvmsg(fd, &out, 0) == 0 and out.msg_flags == 0, "suite22: empty packet");
    assert(api.write(fd, "") == 0 and api.read(fd, &first) == 0, "suite22: empty write");
    assert(api.close(fd) == 0, "suite22: close");
    waitForCleanup();
    cater.io.writeAll(1, passed(22) ++ "UDP messages (scatter, gather, faults and truncation)\n");
}

/// Exercise UDP service.
pub fn checkUdpService() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite23: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "udpechod", "2223", "3", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/udpechod", &argv, &envp);
        api.exitGroup(127);
    }
    _ = waitUdp(2223, .udp_bound, 0);
    network.finishClients(network.startClients("UDP-SERVER"));
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite23: service exit");
    waitForCleanup();
    cater.io.writeAll(1, passed(23) ++ "UDP echo service (two host peers and binary datagrams)\n");
}

/// Exercise resolver.
pub fn checkResolver() void {
    const api = cater.posix;
    const gateway = network.tcpFixture().addressValue();
    const answer = cater.native.lookup("large.test", gateway, 53535) catch |err| {
        cater.io.eprint("suite24: DNS fallback failed ({s})\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(answer == 0xc0000211, "suite24: TCP DNS answer");
    const ip6 = cater.native.lookup6("large.test", .init4(gateway, 53535)) catch |err| {
        cater.io.eprint("suite24: AAAA lookup failed ({s})\n", .{@errorName(err)});
        cater.native.debugPoweroff(1);
    };
    assert(ip6.eql(cater.ipv6.parse("2001:db8::11").?), "suite24: AAAA record over IPv4");
    waitForCleanup();
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "suite24: pipe");
    const pid = api.fork();
    assert(pid >= 0, "suite24: fork");
    if (pid == 0) {
        if (api.dup3(fds[1], 1, 0) != 1) api.exitGroup(2);
        _ = api.close(fds[0]);
        _ = api.close(fds[1]);
        var text: [16]u8 = undefined;
        const ip = cater.ipv4.format(gateway, text[0..15]);
        text[ip.len] = 0;
        const argv = [_:null]?[*:0]const u8{ "udp", text[0..ip.len :0].ptr, "53536", "cater-udp", "2000", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/udp", &argv, &envp);
        api.exitGroup(127);
    }
    _ = api.close(fds[1]);
    var a: [5]u8 = undefined;
    var b: [4]u8 = undefined;
    const vec = [_]posix.IoVec{ posix.IoVec.output(&a), posix.IoVec.output(&b) };
    assert(api.readv(fds[0], &vec) == 9 and mem.eql(u8, &a, "cater") and mem.eql(u8, &b, "-udp"), "suite24: UDP command");
    _ = api.close(fds[0]);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite24: command exit");
    waitForCleanup();
    cater.io.writeAll(1, passed(24) ++ "DNS TCP fallback and UDP client\n");
}

/// Exercise batch.
pub fn checkBatch() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = network.openUdp(0);
    assert(api.connect(fd, &network.udpFixture()) == 0, "suite25: peer");
    const vectors = [_]posix.IoVec{ posix.IoVec.input("one"), .{}, posix.IoVec.input("three") };
    var tx: [3]posix.MMsgHdr = @splat(.{});
    var rx: [3]posix.MMsgHdr = @splat(.{});
    var data: [3][4]u8 = undefined;
    var outputs: [3]posix.IoVec = undefined;
    for (0..3) |i| {
        tx[i].msg_hdr = posix.MsgHdr.init(vectors[i..][0..1]);
        outputs[i] = posix.IoVec.output(&data[i]);
        rx[i].msg_hdr = posix.MsgHdr.init(outputs[i..][0..1]);
    }
    assert(api.sendmmsg(fd, &tx, 0) == 3 and tx[0].msg_len == 3 and tx[1].msg_len == 0 and tx[2].msg_len == 5, "suite25: batch send counts");
    const deadline = posix.Timespec{ .tv_sec = 2 };
    assert(api.recvmmsg(fd, &rx, posix.MSG_TRUNC, &deadline) == 3, "suite25: receive batch");
    assert(rx[0].msg_len == 3 and rx[1].msg_len == 0 and rx[2].msg_len == 5 and rx[2].msg_hdr.msg_flags == posix.MSG_TRUNC, "suite25: receive counts");
    assert(mem.eql(u8, data[0][0..3], "one") and mem.eql(u8, &data[2], "thre"), "suite25: message order");
    assert(api.recvmmsg(fd, &rx, 0, &.{}) == neg(.EAGAIN), "suite25: zero deadline");
    assert(api.recvmmsg(fd, &rx, 0, &.{ .tv_nsec = -1 }) == neg(.EINVAL), "suite25: invalid deadline");
    assert(api.syscall4(posix.Sys.sendmmsg, @intCast(fd), 0, 65, 0) == neg(.EINVAL), "suite25: batch bound");
    assert(api.syscall4(posix.Sys.sendmmsg, @intCast(fd), 0, 1, 0) == neg(.EFAULT), "suite25: invalid array");
    tx[1].msg_hdr.msg_iov = 0;
    tx[1].msg_len = 999;
    assert(api.sendmmsg(fd, &tx, 0) == 1 and tx[1].msg_len == 999, "suite25: partial send");
    assert(api.recvmmsg(fd, &rx, posix.MSG_WAITFORONE, &deadline) == 1, "suite25: first response only");
    assert(api.sendmmsg(fd, tx[0..1], 0) == 1 and api.sendmmsg(fd, tx[2..], 0) == 1, "suite25: prepare partial receive");
    outputs[1].iov_base = 0;
    assert(api.recvmmsg(fd, &rx, 0, &deadline) == 1, "suite25: partial receive");
    outputs[1] = posix.IoVec.output(&data[1]);
    assert(api.recvmmsg(fd, rx[1..2], posix.MSG_DONTWAIT, null) == 1 and mem.eql(u8, &data[1], "thre"), "suite25: failed packet retained");
    assert(api.recvmmsg(fd, &rx, 0, &.{ .tv_nsec = 15_000_000 }) == neg(.EAGAIN), "suite25: batch deadline");
    assert(api.close(fd) == 0, "suite25: close");
    waitForCleanup();
    cater.io.writeAll(1, passed(25) ++ "UDP batches (partial success, deadlines and retry)\n");
}

/// Exercise UDP controls.
pub fn checkControls() void {
    var storage: [16]u8 = undefined;
    const ip = cater.ipv4.format(network.udpFixture().addressValue(), storage[0..15]);
    storage[ip.len] = 0;
    const gateway = storage[0..ip.len :0].ptr;
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path| {
        harness.captureTool(&.{ path, "--udp", gateway }, null, 0, "musl UDP controls passed\n", true);
    }
    harness.tool(&.{ "/bin/udp", "--info", "--ttl", "44", "--tos", "8", gateway, "53536", "hello" }, 0, " ifindex=1 ttl=");
    harness.tool(&.{ "/bin/udp", "--ttl", "0", gateway, "53536", "bad" }, 2, "usage: udp");
    harness.tool(&.{ "/bin/udp", "--tos", "256", gateway, "53536", "bad" }, 2, "usage: udp");
    udpOverflow();
    waitForCleanup();
    cater.io.writeAll(1, passed(47) ++ "IPv4 UDP controls, timestamps, truncation, faults, batches and CLI\n");
}

fn udpOverflow() void {
    const api = cater.posix;
    const fd = network.openUdp(0);
    assert(api.connect(fd, &network.udpFixture()) == 0, "suite47: connect");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and cater.udp.enableInfo(alias) == 0, "suite47: share options");
    var local: posix.SockAddrIn = undefined;
    assert(api.getsockname(fd, &local) == 0, "suite47: local");
    const source = posix.InPktInfo{ .ipi_spec_dst = local.sin_addr, .ipi_ifindex = 1 };
    for (0..5) |_| {
        assert(cater.udp.send(fd, null, "a", .{ .source = source, .ttl = 49, .tos = 8 }, 0) == 1, "suite47: fill queue");
        _ = api.nanosleep(&.{ .tv_nsec = 1_000_000 });
    }
    const row = waitUdp(local.portValue(), .udp_connected, 1);
    assert(row.rx_packets == 4 and row.udp_drops == 1, "suite47: full queue");
    var bytes: [4]u8 = undefined;
    var info = cater.udp.Info{};
    for (0..4) |_| {
        assert(cater.udp.receive(fd, &bytes, &info, 0) == 1 and bytes[0] == 'a', "suite47: drain");
        assert(info.overflows == 0 and info.timestamp != null and info.tos != null, "suite47: snapshot before overflow");
        assert(info.destination.?.sin_port == local.sin_port and info.peer.?.portValue() == 53536, "suite47: address and port");
    }
    assert(api.write(alias, "") == 0 and cater.udp.receive(fd, &bytes, &info, 0) == 0, "suite47: empty reply");
    assert(info.overflows == 1 and info.flags == 0 and info.ttl.? > 0 and info.packet.?.ipi_addr == local.sin_addr, "suite47: overflow metadata");
    assert(api.close(alias) == 0 and api.close(fd) == 0, "suite47: close");
}
