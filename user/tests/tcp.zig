//! U-mode TCP integration checks. PID 1 runs these serially and owns child cleanup.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const native = cater.abi.native;
const support = @import("support.zig");
const passed = support.passed;
const assert = support.assert;
const ro_sentinel = support.ro_sentinel;
const network = @import("network.zig");
const showNetstat = network.showNetstat;
const runNetstat = network.runNetstat;
const waitForCleanup = network.waitForCleanup;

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

fn checkedTcp(rc: i64, operation: []const u8) usize {
    if (rc < 0) {
        cater.io.eprint("[UTEST] FAIL: suite11: {s} returned {d}\n", .{ operation, rc });
        cater.native.debugPoweroff(1);
    }
    return @intCast(rc);
}

/// Exercise TCP.
pub fn checkTcp() void {
    const api = cater.native;
    var info: native.NetInfo = .{};
    assert(api.netInfo(&info) == 0, "suite11: missing interface");
    const gateway = info.gateway;
    assert(api.tcpConnect(gateway, 0) == posix.negErrno(.EINVAL), "suite11: port zero");
    assert(api.tcpConnect(0xffffffff, 53535) == posix.negErrno(.EINVAL), "suite11: broadcast");
    const h: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "connect"));
    const ro: u32 = @intCast(checkedTcp(api.handleDup(h, native.Rights.read), "dup"));
    assert(api.tcpWrite(ro, "x") == posix.negErrno(.EACCES), "suite11: read-only write");
    assert(api.tcpShutdown(ro) == posix.negErrno(.EACCES), "suite11: read-only shutdown");
    assert(cater.posix.syscall3(native.Sys.tcp_write, h, 0, 1) == posix.negErrno(.EFAULT), "suite11: bad source");
    var payload: [3001]u8 = undefined;
    for (&payload, 0..) |*byte, i| byte.* = @intCast(i % 251);
    assert(checkedTcp(api.tcpWriteAll(h, &payload), "send") == payload.len, "suite11: short send");
    _ = checkedTcp(api.tcpShutdown(h), "shutdown");
    assert(api.tcpWrite(h, "x") == posix.negErrno(.EPIPE), "suite11: write after FIN");
    assert(api.handleClose(h) == 0, "suite11: close writer");
    var buf: [337]u8 = undefined;
    assert(api.tcpRead(h, &buf) == posix.negErrno(.EBADF), "suite11: stale handle");
    assert(cater.posix.syscall1(native.Sys.tcp_shutdown, @as(u64, ro) + 0x100000000) == posix.negErrno(.EBADF), "suite11: truncated handle");
    assert(cater.posix.syscall3(native.Sys.tcp_read, ro, 0, 12) == posix.negErrno(.EFAULT), "suite11: bad destination");
    var received: usize = 0;
    while (true) {
        const n = checkedTcp(api.tcpRead(ro, &buf), "receive");
        if (n == 0) break;
        assert(received + n <= 2 * payload.len, "suite11: duplicate bytes");
        for (buf[0..n], 0..) |byte, i| assert(byte == payload[(received + i) % payload.len], "suite11: payload mismatch");
        received += n;
    }
    assert(received == 2 * payload.len and api.handleClose(ro) == 0, "suite11: early EOF");
    const drop: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "reconnect"));
    _ = checkedTcp(api.tcpWriteAll(drop, "DROP"), "implicit close request");
    assert(api.handleClose(drop) == 0, "suite11: implicit close");
    // A new connection can start while the timer retires the old one.
    const next: u32 = @intCast(checkedTcp(api.tcpConnect(gateway, 53535), "reuse after last close"));
    _ = checkedTcp(api.tcpWriteAll(next, "NEXT"), "second send");
    var len: usize = 0;
    while (len < buf.len) {
        const n = checkedTcp(api.tcpRead(next, buf[len..]), "second receive");
        if (n == 0) break;
        len += n;
    }
    assert(mem.eql(u8, buf[0..len], "done"), "suite11: peer close");
    _ = checkedTcp(api.tcpShutdown(next), "last ACK");
    assert(api.handleClose(next) == 0, "suite11: close");
    cater.io.writeAll(1, passed(11) ++ "TCP streams (3001 sent, 6002 received, both close orders)\n");
}

// Exercise a real image replacement. The CLOEXEC socket and dup3 alias must
// disappear, while an ordinary duplicate still refers to the connected stream.
/// Check descriptor inheritance after replacing the child image.
pub fn socketChild(original: []const u8) u8 {
    const api = cater.posix;
    const fd = std.fmt.parseInt(i32, original, 10) catch return 61;
    var st: posix.Stat = .{};
    if (api.fstat(fd, &st) != posix.negErrno(.EBADF)) return 62;
    if (api.fstat(60, &st) != posix.negErrno(.EBADF)) return 63;
    if (api.fstat(59, &st) != 0 or st.st_mode & posix.S_IFMT != posix.S_IFSOCK) return 64;
    if (api.write(59, "EXEC") != 4) return 65;
    return 0;
}

fn checkSocketErrors(fd: i32, peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    assert(api.socket(999, posix.SOCK_STREAM, 0) == neg(.EAFNOSUPPORT), "suite12: address family");
    assert(api.socket(posix.AF_INET, 3, 0) == neg(.ESOCKTNOSUPPORT), "suite12: raw socket type");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM, 17) == neg(.EPROTONOSUPPORT), "suite12: protocol");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM | 0x40000000, 0) == neg(.EINVAL), "suite12: unknown flags");
    assert(api.socket(posix.AF_INET, posix.SOCK_STREAM | 0x100, 0) == neg(.EINVAL), "suite12: unknown flags");
    assert(api.connect(-1, peer) == neg(.EBADF), "suite12: invalid fd");
    assert(api.connect(0, peer) == neg(.ENOTSOCK), "suite12: console connect");
    assert(api.shutdown(1, posix.SHUT_RD) == neg(.ENOTSOCK), "suite12: console shutdown");
    assert(api.syscall3(posix.Sys.connect, @intCast(fd), 0, 16) == neg(.EFAULT), "suite12: invalid address pointer");
    for ([_]u64{ 0, 15, 129 }) |len| {
        assert(api.syscall3(posix.Sys.connect, @intCast(fd), @intFromPtr(peer), len) == neg(.EINVAL), "suite12: address length");
    }
    var bad = peer.*;
    bad.sin_family = 10;
    assert(api.connect(fd, &bad) == neg(.EAFNOSUPPORT), "suite12: endpoint family");
    assert(api.connect(fd, &posix.SockAddrIn.init(0xffffffff, 80)) == neg(.EINVAL), "suite12: broadcast");
    assert(api.connect(fd, &posix.SockAddrIn.init(peer.addressValue(), 0)) == neg(.EINVAL), "suite12: zero port");
    var buf: [4]u8 = undefined;
    assert(api.read(fd, &buf) == neg(.ENOTCONN), "suite12: unconnected read");
    assert(api.write(fd, "x") == neg(.EPIPE), "suite12: unconnected write");
    assert(api.shutdown(fd, posix.SHUT_WR) == neg(.ENOTCONN), "suite12: unconnected shutdown");
    assert(api.shutdown(fd, 3) == neg(.EINVAL), "suite12: invalid shutdown");
    assert(api.lseek(fd, 0, posix.SEEK_SET) == neg(.ESPIPE), "suite12: socket seek");
    assert(api.mmap(0, 4096, posix.PROT_READ, posix.MAP_PRIVATE, fd, 0) == neg(.ENODEV), "suite12: socket mmap");
    assert(api.dup3(fd, 59, posix.O_NONBLOCK) == neg(.EINVAL), "suite12: dup3 flags");

    // Exhaust descriptors without using more TCP connections. An unsuccessful
    // socket creation must leave the shared file and table reusable.
    var copies: [64]i32 = undefined;
    var count: usize = 0;
    while (count < copies.len) {
        const dup = api.dup(fd);
        if (dup == neg(.EMFILE)) break;
        assert(dup >= 0, "suite12: dup failed before table full");
        copies[count] = @intCast(dup);
        count += 1;
    }
    assert(count > 0 and api.socket(posix.AF_INET, posix.SOCK_STREAM, 0) == neg(.EMFILE), "suite12: descriptor limit");
    for (copies[0..count]) |copy| assert(api.close(copy) == 0, "suite12: cleanup duplicates");
}

fn checkSocketExec(fd: i32) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite12: fork");
    if (pid == 0) {
        if (api.write(fd, "FORK") != 4) api.exitGroup(51);
        if (api.dup3(fd, 59, 0) != 59 or api.dup3(fd, 60, posix.O_CLOEXEC) != 60) api.exitGroup(52);
        var buf: [12]u8 = @splat(0);
        _ = std.fmt.bufPrint(&buf, "{d}", .{fd}) catch api.exitGroup(53);
        const argv = [_:null]?[*:0]const u8{ "utest", "--socket-child", @ptrCast(&buf), null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/utest", &argv, &envp);
        api.exitGroup(54);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid, "suite12: wait4");
    if (status != 0) cater.io.eprint("[UTEST] socket child status {d}\n", .{status});
    assert(status == 0, "suite12: socket inheritance");
}

fn checkSocketIo(fd: i32, alias: i32) void {
    const api = cater.posix;
    assert(api.writeRaw(fd, 0, 1) == posix.negErrno(.EFAULT), "suite12: bad write pointer");
    const data: [5000]u8 = @splat(0x5a);
    const vec = [_]posix.IoVec{
        .{ .iov_base = @intFromPtr(&data), .iov_len = data.len },
        .{ .iov_base = @intFromPtr("DONE"), .iov_len = 4 },
    };
    const first = api.syscall3(posix.Sys.writev, @intCast(alias), @intFromPtr(&vec), vec.len);
    assert(first > 0 and first < data.len, "suite12: short writev");
    var sent: usize = @intCast(first);
    while (sent < data.len) {
        const n = api.write(fd, data[sent..]);
        assert(n > 0, "suite12: write suffix");
        sent += @intCast(n);
    }
    assert(api.write(alias, "DONE") == 4, "suite12: alias write");
    assert(api.shutdown(fd, posix.SHUT_WR) == 0, "suite12: shutdown write");
    assert(api.write(alias, "x") == posix.negErrno(.EPIPE), "suite12: shared shutdown");
    assert(api.close(fd) == 0 and api.close(fd) == posix.negErrno(.EBADF), "suite12: close");
    assert(api.readRaw(alias, @intFromPtr(ro_sentinel.ptr), 4) == posix.negErrno(.EFAULT), "suite12: read-only destination");
    // The first byte is writable. Fault on the second page after the stream
    // has reserved a prefix, then verify the retry still sees byte zero.
    const pages = api.mmap(0, 8192, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_PRIVATE | posix.MAP_ANONYMOUS, -1, 0);
    assert(pages > 0, "suite12: destination mapping");
    const base: u64 = @intCast(pages);
    assert(api.munmap(base + 4096, 4096) == 0, "suite12: unmap guard");
    assert(api.readRaw(alias, base + 4095, 8) == posix.negErrno(.EFAULT), "suite12: cross-page read");
    assert(api.munmap(base, 4096) == 0, "suite12: unmap destination");
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const got = api.read(alias, buf[n..][0..@min(3, buf.len - n)]);
        assert(got >= 0, "suite12: read");
        if (got == 0) break;
        n += @intCast(got);
    }
    assert(mem.eql(u8, buf[0..n], "shared stream"), "suite12: response");
    assert(api.close(alias) == 0, "suite12: close alias");
}

/// Exercise sockets.
pub fn checkSockets() void {
    const api = cater.posix;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "suite12: missing interface");
    const peer = posix.SockAddrIn.init(info.gateway, 53535);
    const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_CLOEXEC, 0));
    assert(fd >= 3, "suite12: socket");
    checkSocketErrors(fd, &peer);
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.connect(alias, &peer) == 0, "suite12: connect via alias");
    assert(api.connect(fd, &peer) == posix.negErrno(.EISCONN), "suite12: repeated connect");
    checkSocketExec(fd);
    checkSocketIo(fd, alias);

    const second: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM, posix.IPPROTO_TCP));
    assert(second == fd and api.connect(second, &peer) == 0, "suite12: reuse lowest descriptor");
    assert(api.dup3(second, 59, 0) == 59, "suite12: alias for shutdown");
    assert(api.shutdown(second, posix.SHUT_RD) == 0, "suite12: stop reads");
    var byte: [1]u8 = undefined;
    assert(api.read(59, &byte) == 0, "suite12: EOF across aliases");
    assert(api.write(59, "NEXT") == 4, "suite12: send after read shutdown");
    assert(api.shutdown(59, posix.SHUT_RDWR) == 0, "suite12: full shutdown");
    assert(api.write(second, "x") == posix.negErrno(.EPIPE), "suite12: full shutdown write");
    assert(api.close(59) == 0 and api.close(second) == 0, "suite12: cleanup");
    cater.io.writeAll(1, passed(12) ++ "POSIX socket descriptors (dup, fork, exec, shutdown and reuse)\n");
}

fn localPort(fd: i32, peer: posix.SockAddrIn) u16 {
    const api = cater.posix;
    var remote: posix.SockAddrIn = undefined;
    var local: posix.SockAddrIn = undefined;
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "TCP: missing interface");
    assert(api.getpeername(fd, &remote) == 0 and mem.eql(u8, mem.asBytes(&remote), mem.asBytes(&peer)), "TCP: peer endpoint");
    assert(api.getsockname(fd, &local) == 0 and local.addressValue() == info.address and local.portValue() >= 49152, "TCP: local endpoint");
    return local.portValue();
}

fn expectTimeout(fd: i32, us: u64) void {
    const api = cater.posix;
    var value: posix.Timeval = undefined;
    var len: u32 = @sizeOf(posix.Timeval);
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, mem.asBytes(&value), &len) == 0 and len == 16, "timeout: get");
    assert(value.tv_sec == us / 1_000_000 and value.tv_usec == us % 1_000_000, "timeout: value");
}

fn checkOptions(fd: i32, kind: u32) void {
    const api = cater.posix;
    var actual: u32 = 0;
    var len: u32 = 4;
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_TYPE, mem.asBytes(&actual), &len) == 0 and actual == kind, "options: type");
    const bad: posix.Timeval = .{ .tv_usec = 1000000 };
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, mem.asBytes(&bad)) == posix.negErrno(.EINVAL), "options: invalid timeval");
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, "x") == posix.negErrno(.EINVAL), "options: short input");
    assert(api.setsockopt(fd, posix.SOL_SOCKET, posix.SO_TYPE, "x") == posix.negErrno(.ENOPROTOOPT), "options: read only");
    assert(api.syscall6(posix.Sys.getsockopt, @intCast(fd), posix.SOL_SOCKET, posix.SO_TYPE, 0, @intFromPtr(&len), 0) == posix.negErrno(.EFAULT), "options: bad pointer");
    assert(api.setReceiveTimeout(fd, 0) == 0, "options: clear deadline");
    expectTimeout(fd, 0);
    const dup: i32 = @intCast(api.dup(fd));
    assert(api.setReceiveTimeout(dup, 30000) == 0 and api.close(dup) == 0, "options: alias");
    expectTimeout(fd, 30000);
}

fn finishTagged(fd: i32, tag: u8) void {
    const api = cater.posix;
    const request = [_]u8{ 'S', 'L', 'O', 'T', tag };
    var reply: [2]u8 = undefined;
    assert(api.write(fd, &request) == request.len and api.shutdown(fd, posix.SHUT_WR) == 0, "TCP: send tag");
    assert(api.read(fd, &reply) == 1 and reply[0] == tag and api.read(fd, &reply) == 0, "TCP: wrong tag or EOF");
    assert(api.close(fd) == 0, "TCP: close tagged socket");
}

fn checkParallelOpens(peer: *const posix.SockAddrIn) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite14: fork clients");
    // Both processes issue active opens against the same server without
    // waiting for the other process to finish its handshake or teardown.
    const fd = network.openStream();
    assert(api.connect(fd, peer) == 0, "suite14: process connect");
    finishTagged(fd, if (pid == 0) 'C' else 'P');
    if (pid == 0) api.exitGroup(0);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite14: parallel child");
}

/// Exercise parallel TCP.
pub fn checkParallelTcp() void {
    const api = cater.posix;
    const peer = network.tcpFixture();
    const gateway = peer.addressValue();
    checkParallelOpens(&peer);
    waitForCleanup();
    const stalled = network.openStream();
    var addr: posix.SockAddrIn = undefined;
    assert(api.getsockname(stalled, &addr) == 0 and addr.portValue() == 0, "suite14: unconnected endpoint");
    assert(api.getpeername(stalled, &addr) == posix.negErrno(.ENOTCONN), "suite14: missing peer");
    assert(api.connect(stalled, &peer) == 0, "suite14: stalled connection");
    const port = localPort(stalled, peer);
    const slow = network.openStream();
    assert(api.connect(slow, &peer) == 0 and localPort(slow, peer) != port, "suite14: second connection");
    const rc = cater.native.tcpConnect(gateway, peer.portValue());
    assert(rc >= 0, "suite14: native connection");
    const h: u32 = @intCast(rc);
    const udp = network.openUdp(0);
    assert(api.getpeername(udp, &addr) == posix.negErrno(.ENOTCONN), "suite14: UDP peer");
    assert(api.bind(udp, &posix.SockAddrIn.init(0, 0)) == 0, "suite14: UDP bind");
    assert(api.write(stalled, "FILL") == 4, "suite14: fill window");
    var records: [native.endpoint_capacity]native.EndpointInfo = undefined;
    assert(api.syscall2(native.Sys.net_endpoints, 0, 1) == posix.negErrno(.EFAULT), "suite14: snapshot fault");
    assert(cater.native.netEndpoints(records[0..1]) == 1, "suite14: snapshot bound");
    // A TCP sender may hold a short segment when less than one MSS fits.
    // Host tests fill all 12288 bytes deterministically. Here require that a
    // full segment cannot fit and that other sockets still make progress.
    var stalled_bytes: u16 = 0;
    for (0..200) |_| {
        assert(cater.native.netEndpoints(&records) == 4, "suite14: endpoint count");
        for (records[0..3]) |row| {
            assert(row.state == .established and row.remote_port == peer.portValue(), "suite14: TCP state");
            if (row.local_port == port) stalled_bytes = row.rx_bytes;
        }
        if (stalled_bytes > 12288 - 1460) break;
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    var stats: [native.tcp_capacity]native.TcpStats = undefined;
    assert(api.syscall2(native.Sys.tcp_stats, 0, 1) == posix.negErrno(.EFAULT), "suite14: stats fault");
    assert(cater.native.tcpStats(stats[0..0]) == 0 and cater.native.tcpStats(stats[0..1]) == 1, "suite14: stats capacity");
    assert(cater.native.tcpStats(&stats) == 3, "suite14: TCP flow count");
    var matched = false;
    for (stats[0..3]) |row| {
        if (row.endpoint.local_port != port) continue;
        matched = row.acked == 4 and row.received >= stalled_bytes and row.endpoint.rx_bytes + row.receive_window == 12288 and
            row.cwnd >= row.peer_mss and row.rto_us != 0;
    }
    assert(matched, "suite14: flow statistics");
    runNetstat(true);
    assert(stalled_bytes > 12288 - 1460 and stalled_bytes <= 12288 and records[3].state == .udp_bound, "suite14: receive window or UDP state");
    var buf: [512]u8 = undefined;
    checkOptions(slow, posix.SOCK_STREAM);
    checkOptions(udp, posix.SOCK_DGRAM);
    assert(api.read(slow, &buf) == posix.negErrno(.EAGAIN), "suite14: TCP timeout");
    assert(api.recvfrom(udp, &buf, 0, null) == posix.negErrno(.EAGAIN), "suite14: UDP timeout");
    assert(api.setReceiveTimeout(slow, 2000000) == 0, "suite14: restore timeout");
    assert(cater.native.tcpWriteAll(h, "SLOTN") == 5 and cater.native.tcpShutdown(h) == 0, "suite14: native write");
    assert(cater.native.tcpRead(h, &buf) == 1 and buf[0] == 'N' and cater.native.tcpRead(h, &buf) == 0, "suite14: native reply");
    assert(cater.native.handleClose(h) == 0, "suite14: native close");
    assert(cater.native.ping(gateway) >= 0, "suite14: concurrent ICMP");
    assert((cater.native.lookup("cater.test", gateway, 53535) catch 0) == 0xc0000211, "suite14: concurrent DNS");
    finishTagged(slow, 'P');
    const count = cater.native.netEndpoints(&records);
    assert(count >= 2, "suite14: active endpoints");
    var preserved = false;
    for (records[0..@intCast(count)]) |row| {
        if (row.local_port == port and row.state == .established and row.rx_bytes >= stalled_bytes) preserved = true;
    }
    assert(preserved, "suite14: stalled stream changed during independent I/O");
    var total: usize = 0;
    while (true) {
        const n = api.read(stalled, &buf);
        assert(n >= 0 and mem.allEqual(u8, buf[0..@intCast(n)], 0x6b), "suite14: mixed bytes");
        if (n == 0) break;
        total += @intCast(n);
    }
    assert(total == 16384 and api.shutdown(stalled, posix.SHUT_WR) == 0, "suite14: resume full window");
    assert(api.close(stalled) == 0 and api.close(udp) == 0, "suite14: cleanup");
    waitForCleanup();
    cater.io.writeAll(1, passed(14) ++ "Parallel TCP (native, POSIX, flow control, timeouts and netstat)\n");
}

/// Exercise TCP capacity.
pub fn checkTcpCapacity() void {
    const api = cater.posix;
    const peer = network.tcpFixture();
    var fds: [native.tcp_capacity]i32 = undefined;
    var ports: [native.tcp_capacity]u16 = undefined;
    for (&fds, 0..) |*fd, i| {
        fd.* = network.openStream();
        assert(api.connect(fd.*, &peer) == 0, "suite15: fill table");
        const port = localPort(fd.*, peer);
        assert(mem.indexOfScalar(u16, ports[0..i], port) == null, "suite15: repeated local port");
        ports[i] = port;
    }
    const extra = network.openStream();
    assert(api.connect(extra, &peer) == posix.negErrno(.ENOBUFS), "suite15: table limit");
    assert(cater.native.tcpConnect(peer.addressValue(), peer.portValue()) == posix.negErrno(.ENOBUFS), "suite15: shared limit");
    const middle = fds.len / 2;
    finishTagged(fds[middle], middle);
    assert(api.connect(extra, &peer) == 0, "suite15: reuse after close");
    assert(mem.indexOfScalar(u16, &ports, localPort(extra, peer)) == null, "suite15: premature port reuse");
    fds[middle] = extra;
    for (0..fds.len) |index| {
        const i = fds.len - 1 - index;
        finishTagged(fds[i], if (i == middle) 0xff else @intCast(i));
    }
    waitForCleanup();
    cater.io.writeAll(1, passed(15) ++ "TCP capacity (16 concurrent clients, slot reuse and cleanup)\n");
}

fn echoAccepted(fd: i32) void {
    const api = cater.posix;
    var buffer: [32]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const n = api.read(fd, buffer[used..]);
        assert(n >= 0, "suite16: read");
        if (n == 0) break;
        used += @intCast(n);
    }
    assert(used == 5 or used == 6, "suite16: stream size");
    assert(api.write(fd, buffer[0..used]) == used, "suite16: echo");
    assert(api.shutdown(fd, posix.SHUT_WR) == 0 and api.close(fd) == 0, "suite16: close");
}

fn checkAcceptLimit(server: i32) void {
    const api = cater.posix;
    var copies: [64]i32 = undefined;
    var count: usize = 0;
    while (count < copies.len) {
        const rc = api.dup(server);
        if (rc == posix.negErrno(.EMFILE)) break;
        assert(rc >= 0, "suite16: descriptor allocation");
        copies[count] = @intCast(rc);
        count += 1;
    }
    assert(api.accept(server, null) == posix.negErrno(.EMFILE), "suite16: descriptor exhaustion");
    for (copies[0..count]) |fd| assert(api.close(fd) == 0, "suite16: descriptor cleanup");
    network.waitForListener(2, 2);
}

fn checkListenerCleanup() void {
    const api = cater.posix;
    const any = posix.SockAddrIn.init(0, 2222);
    const server = network.openStream();
    assert(api.bind(server, &any) == 0 and api.listen(server, 1) == 0, "suite16: pending close setup");
    const control = network.startClients("DROPQ");
    network.waitForListener(1, 1);
    assert(api.close(server) == 0, "suite16: pending close");
    const next = network.openStream();
    assert(api.bind(next, &any) == 0, "suite16: reuse port with pending close");
    network.finishClients(control);
    assert(api.close(next) == 0, "suite16: release reused port");
    waitForCleanup();

    var bound: [native.listener_capacity]i32 = undefined;
    for (&bound) |*fd| {
        fd.* = network.openStream();
        assert(api.listen(fd.*, 1) == 0, "suite16: fill binding table");
    }
    const extra = network.openStream();
    assert(api.listen(extra, 1) == posix.negErrno(.ENOBUFS), "suite16: binding limit");
    for (bound) |fd| assert(api.close(fd) == 0, "suite16: release bindings");
    assert(api.listen(extra, 1) == 0 and api.close(extra) == 0, "suite16: retry binding");
    const active = network.openStream();
    const local = posix.SockAddrIn.init(0, 41022);
    assert(api.bind(active, &local) == 0 and api.connect(active, &network.tcpFixture()) == 0, "suite16: bound connect");
    var actual: posix.SockAddrIn = undefined;
    assert(api.getsockname(active, &actual) == 0 and actual.portValue() == local.portValue(), "suite16: selected source");
    finishTagged(active, 'B');
    waitForCleanup();
}

/// Exercise listeners.
pub fn checkListeners() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const any = posix.SockAddrIn.init(0, 2222);
    const fd = network.openStream();
    const replacement = network.openStream();
    const udp = network.openUdp(0);
    var local: posix.SockAddrIn = undefined;
    var peer: posix.SockAddrIn = undefined;
    assert(api.listen(0, 2) == neg(.ENOTSOCK) and api.listen(-1, 1) == neg(.EBADF), "suite16: invalid descriptors");
    assert(api.listen(udp, 1) == neg(.EOPNOTSUPP) and api.accept(udp, null) == neg(.EOPNOTSUPP), "suite16: UDP listener");
    assert(api.bind(udp, &any) == 0 and api.close(udp) == 0, "suite16: UDP namespace");
    assert(api.accept(fd, null) == neg(.EINVAL), "suite16: unbound accept");
    assert(api.bind(fd, &network.tcpFixture()) == neg(.EADDRNOTAVAIL), "suite16: nonlocal bind");
    assert(api.bind(fd, &any) == 0 and api.bind(fd, &any) == neg(.EINVAL), "suite16: bind");
    assert(api.getsockname(fd, &local) == 0 and local.portValue() == 2222, "suite16: local port");
    assert(api.bind(replacement, &any) == neg(.EADDRINUSE), "suite16: duplicate bind");
    assert(api.listen(fd, 0) == 0, "suite16: listen");
    network.waitForListener(0, 1);
    var enabled: u32 = 0;
    var size: u32 = 4;
    assert(api.getsockopt(fd, posix.SOL_SOCKET, posix.SO_ACCEPTCONN, mem.asBytes(&enabled), &size) == 0 and enabled == 1, "suite16: SO_ACCEPTCONN");
    assert(api.setReceiveTimeout(fd, 30000) == 0 and api.accept(fd, null) == neg(.EAGAIN), "suite16: accept deadline");
    assert(api.accept4(fd, null, 0x40000000) == neg(.EINVAL), "suite16: accept flags");
    assert(api.setReceiveTimeout(fd, 4000000) == 0 and api.listen(fd, 2) == 0, "suite16: resize");
    const alias: i32 = @intCast(api.dup(fd));
    assert(alias >= 0 and api.close(fd) == 0, "suite16: duplicate listener");
    assert(api.connect(alias, &network.tcpFixture()) == neg(.EINVAL), "suite16: connect listening socket");
    assert(api.fcntl(alias, posix.F_SETFL, posix.O_NONBLOCK) == 0, "suite16: nonblocking listener");
    assert(api.accept(alias, null) == neg(.EAGAIN), "suite16: empty accept");
    var item = [_]posix.PollFd{.{ .fd = alias, .events = posix.POLLIN }};
    assert(api.poll(&item, 0) == 0, "suite16: empty listener readiness");
    const control = network.startClients("PAIR");
    assert(api.poll(&item, 4000) == 1 and item[0].revents == posix.POLLIN, "suite16: listener ready");
    network.waitForListener(2, 2);
    showNetstat();
    checkAcceptLimit(alias);
    assert(api.syscall3(posix.Sys.accept, @intCast(alias), @intFromPtr(&peer), 0) == neg(.EFAULT), "suite16: address length fault");
    const first: i32 = @intCast(api.accept(alias, &peer));
    assert(first >= 0 and peer.sin_family == posix.AF_INET and peer.portValue() != 0, "suite16: first accept");
    assert(api.getpeername(first, &local) == 0 and mem.eql(u8, mem.asBytes(&peer), mem.asBytes(&local)), "suite16: peer");
    expectTimeout(first, 4000000);
    assert(api.fcntl(first, posix.F_GETFL, 0) == posix.O_RDWR, "suite16: accept inherited O_NONBLOCK");
    const second: i32 = @intCast(api.accept4(alias, null, posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK));
    assert(second >= 0 and api.getpeername(second, &local) == 0 and local.sin_port != peer.sin_port, "suite16: distinct peers");
    assert(api.getsockname(second, &local) == 0 and local.portValue() == 2222 and local.addressValue() != 0, "suite16: accepted local");
    assert(api.poll(&item, 0) == 0, "suite16: listener drained");
    assert(api.fcntl(second, posix.F_GETFL, 0) == posix.O_RDWR | posix.O_NONBLOCK, "suite16: accept4 mode");
    assert(api.fcntl(second, posix.F_GETFD, 0) == posix.FD_CLOEXEC, "suite16: accept4 cloexec");
    assert(api.fcntl(second, posix.F_SETFL, 0) == 0, "suite16: restore mode");
    assert(api.close(alias) == 0 and api.bind(replacement, &any) == 0, "suite16: rebind while children active");
    assert(api.close(replacement) == 0, "suite16: replacement close");
    echoAccepted(second);
    echoAccepted(first);
    network.finishClients(control);
    const automatic = network.openStream();
    assert(api.listen(automatic, 1000) == 0 and api.getsockname(automatic, &local) == 0 and local.portValue() >= 49152, "suite16: automatic bind");
    assert(api.close(automatic) == 0, "suite16: close automatic listener");
    waitForCleanup();
    checkListenerCleanup();
    cater.io.writeAll(1, passed(16) ++ "TCP listeners (bind, backlog, accept, close and port reuse)\n");
}

/// Exercise echo.
pub fn checkEcho() void {
    // Reuse kernel stack addresses across CPUs while handlers and their
    // parent exit, drop inherited sockets and wake wait4 concurrently.
    for (0..4) |_| runForkedEcho();
    cater.io.writeAll(1, passed(17) ++ "Echo server (four rounds of paired clients and child reaping)\n");
}

fn runForkedEcho() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite17: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "echod", "--fork", "2222", "2", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/echod", &argv, &envp);
        api.exitGroup(127);
    }
    network.waitForListener(0, 8);
    const control = network.startClients("ECHO");
    network.finishClients(control);
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite17: server exit");
    waitForCleanup();
}

/// Exercise transfers.
pub fn checkTransfers() void {
    const api = cater.posix;
    waitForCleanup();
    const gateway = network.tcpFixture().addressValue();
    var text: [16]u8 = undefined;
    const ip = cater.ipv4.format(gateway, text[0..15]);
    text[ip.len] = 0;
    const host = text[0..ip.len :0].ptr;
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, 0) == 0, "suite26: pipe");
    const sender = api.fork();
    assert(sender >= 0, "suite26: fork client");
    if (sender == 0) {
        if (api.dup3(pipe[1], 1, 0) != 1) api.exitGroup(2);
        _ = api.close(pipe[0]);
        _ = api.close(pipe[1]);
        const argv = [_:null]?[*:0]const u8{ "tcp", host, "53535", "/data/check.bin", null };
        _ = api.execve("/bin/tcp", &argv, &envp);
        api.exitGroup(127);
    }
    _ = api.close(pipe[1]);
    var bytes: [1032]u8 = undefined;
    var got: usize = 0;
    while (got < bytes.len) {
        const n = api.read(pipe[0], bytes[got..]);
        assert(n >= 0, "suite26: read echo");
        if (n == 0) break;
        got += @intCast(n);
    }
    _ = api.close(pipe[0]);
    var status: i32 = 0;
    assert(api.wait4(@intCast(sender), &status, 0) == sender and status == 0, "suite26: file transfer");
    assert(got == 1031, "suite26: file size");
    const file: i32 = @intCast(api.open("/data/check.bin", posix.O_RDONLY, 0));
    var expected: [1031]u8 = undefined;
    assert(file >= 0 and api.read(file, &expected) == got and api.close(file) == 0, "suite26: read file");
    assert(mem.eql(u8, &expected, bytes[0..got]), "suite26: file contents");
    waitForCleanup();

    const bench = api.fork();
    assert(bench >= 0, "suite26: fork benchmark");
    if (bench == 0) {
        const argv = [_:null]?[*:0]const u8{ "tcp", "--bench", host, "53535", "65539", "4", null };
        _ = api.execve("/bin/tcp", &argv, &envp);
        api.exitGroup(127);
    }
    assert(api.wait4(@intCast(bench), &status, 0) == bench and status == 0, "suite26: benchmark");
    waitForCleanup();
    var stats: [native.tcp_capacity]native.TcpStats = undefined;
    assert(cater.native.tcpStats(&stats) == 0, "suite26: flow cleanup");
    cater.io.writeAll(1, passed(26) ++ "TCP transfers (binary file and four concurrent echo streams)\n");
}

/// Exercise streams.
pub fn checkStreams() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = network.openStream();
    const peer = network.tcpFixture();
    assert(api.connect(fd, &peer) == 0, "suite28: connect");
    const alias: i32 = @intCast(api.dup(fd));
    var buf: [8]u8 = undefined;
    const flags = api.fcntl(fd, posix.F_GETFL, 0);
    assert(api.recv(alias, &buf, posix.MSG_DONTWAIT) == neg(.EAGAIN) and api.fcntl(fd, posix.F_GETFL, 0) == flags, "suite28: per-call flags");
    const src = [_]posix.IoVec{ posix.IoVec.input("N"), .{}, posix.IoVec.input("EXT") };
    var msg = posix.MsgHdr.init(&src);
    msg.msg_controllen = 1;
    assert(api.sendmsg(alias, &msg, 0) == neg(.EOPNOTSUPP), "suite28: controls");
    msg.msg_controllen = 0;
    assert(api.sendto(fd, "!", 0, &peer) == neg(.EISCONN), "suite28: destination");
    assert(api.sendmsg(fd, &msg, posix.MSG_NOSIGNAL) == 4, "suite28: gather");
    assert(network.waitReady(fd, posix.POLLRDHUP) & posix.POLLRDHUP != 0, "suite28: peer EOF");
    var dst = [_]posix.IoVec{ posix.IoVec.output(buf[0..2]), .{}, .{ .iov_len = 2 } };
    var out = posix.MsgHdr.init(&dst);
    assert(api.recvmsg(fd, &out, 0) == neg(.EFAULT), "suite28: faulting vector");
    assert(api.syscall6(posix.Sys.recvfrom, @intCast(fd), @intFromPtr(&buf), 4, 0, @intFromPtr(&peer), @intFromPtr(ro_sentinel.ptr)) == neg(.EFAULT), "suite28: metadata fault");
    dst[2] = posix.IoVec.output(buf[2..]);
    out.msg_namelen = 16;
    out.msg_controllen = 64;
    out.msg_flags = 0xffff;
    const edge_set = network.watchReadEdge(fd);
    assert(api.recvmsg(alias, &out, posix.MSG_PEEK) == 4 and mem.eql(u8, buf[0..4], "done"), "suite28: peek");
    assert(out.msg_namelen == 0 and out.msg_controllen == 0 and out.msg_flags == 0, "suite28: stream fields");
    assert(api.recv(fd, buf[0..1], posix.MSG_PEEK) == 1 and buf[0] == 'd', "suite28: repeated peek");
    network.checkPeekEdge(edge_set, "suite28: TCP peek raised an extra read edge");
    assert(api.readv(alias, &dst) == 4 and mem.eql(u8, buf[0..4], "done"), "suite28: shared prefix");
    assert(api.recvmsg(fd, &out, 0) == 0 and api.shutdown(fd, posix.SHUT_WR) == 0, "suite28: EOF");
    assert(api.send(alias, "!", posix.MSG_NOSIGNAL) == neg(.EPIPE), "suite28: broken pipe");
    assert(api.close(fd) == 0 and api.close(alias) == 0, "suite28: aliases");

    const echo = network.openStream();
    assert(api.connect(echo, &peer) == 0, "suite28: batch connect");
    var outputs = [_]posix.IoVec{ posix.IoVec.output(buf[0..2]), posix.IoVec.output(buf[2..4]) };
    var rx = [_]posix.MMsgHdr{ .{ .msg_hdr = posix.MsgHdr.init(outputs[0..1]) }, .{ .msg_hdr = posix.MsgHdr.init(outputs[1..]) } };
    assert(api.recvmmsg(echo, &rx, 0, &.{ .tv_nsec = 20_000_000 }) == neg(.EAGAIN), "suite28: receive deadline");
    const input = [_]posix.IoVec{ posix.IoVec.input("CT"), posix.IoVec.input("CP") };
    var tx = [_]posix.MMsgHdr{ .{ .msg_hdr = posix.MsgHdr.init(input[0..1]) }, .{ .msg_hdr = posix.MsgHdr.init(input[1..]) } };
    assert(api.sendmmsg(echo, &tx, 0) == 2 and tx[0].msg_len == 2 and tx[1].msg_len == 2, "suite28: batch send");
    assert(api.recvmmsg(echo, &rx, 0, &.{ .tv_sec = 3 }) == 2 and rx[0].msg_len == 2 and rx[1].msg_len == 2 and mem.eql(u8, buf[0..4], "CTCP"), "suite28: batch echo");
    var block: [4101]u8 = undefined;
    for (&block, 0..) |*byte, i| byte.* = @truncate(i * 37);
    const large = [_]posix.IoVec{posix.IoVec.input(&block)};
    tx[0].msg_hdr = posix.MsgHdr.init(&large);
    tx[1].msg_len = 999;
    assert(api.sendmmsg(echo, &tx, 0) == 1 and tx[0].msg_len > 0 and tx[0].msg_len < block.len and tx[1].msg_len == 999, "suite28: short send stops batch");
    assert(api.shutdown(echo, posix.SHUT_WR) == 0, "suite28: half close");
    var chunk: [512]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = api.recv(echo, &chunk, 0);
        assert(n >= 0, "suite28: echo");
        if (n == 0) break;
        const end = total + @as(usize, @intCast(n));
        assert(end <= tx[0].msg_len and mem.eql(u8, block[total..end], chunk[0..@intCast(n)]), "suite28: no skipped bytes");
        total = end;
    }
    assert(total == tx[0].msg_len and api.recvmmsg(echo, &rx, posix.MSG_WAITFORONE, null) == 1 and rx[0].msg_len == 0, "suite28: single EOF");
    assert(api.close(echo) == 0, "suite28: close");
    waitForCleanup();
    cater.io.writeAll(1, passed(28) ++ "Stream messages (peek, gather, faults, batches, short sends and EOF)\n");
}
