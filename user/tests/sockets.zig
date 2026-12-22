//! U-mode sockets integration checks. PID 1 runs these serially and owns child cleanup.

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
const waitForCleanup = network.waitForCleanup;
const waitUdp = network.waitForEndpoint;

/// Exercise poll.
pub fn checkPoll() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    var pipes: [2]i32 = undefined;
    assert(api.pipe2(&pipes, posix.O_CLOEXEC | posix.O_NONBLOCK) == 0, "suite18: pipe");
    const reader = pipes[0];
    const writer = pipes[1];
    assert(api.fcntl(reader, posix.F_GETFD, 0) == posix.FD_CLOEXEC, "suite18: pipe flags");
    const alias: i32 = @intCast(api.fcntl(reader, posix.F_DUPFD_CLOEXEC, 20));
    assert(alias == 20 and api.fcntl(alias, posix.F_SETFD, 0) == 0, "suite18: duplicate");
    assert(api.fcntl(alias, posix.F_GETFD, 0) == 0 and api.fcntl(reader, posix.F_GETFD, 0) == 1, "suite18: descriptor isolation");
    assert(api.fcntl(reader, posix.F_DUPFD, 64) == neg(.EINVAL) and api.fcntl(-1, posix.F_GETFD, 0) == neg(.EBADF), "suite18: fcntl bounds");
    assert(api.fcntl(alias, 999, 0) == neg(.EINVAL), "suite18: invalid command");
    var events = [_]posix.PollFd{
        .{ .fd = reader, .events = posix.POLLIN, .revents = 0xffff },
        .{ .fd = writer, .events = posix.POLLOUT },
        .{ .fd = -1, .events = 0xffff, .revents = 0xffff },
        .{ .fd = 64 },
        .{ .fd = alias, .events = posix.POLLIN },
    };
    assert(api.ppoll(&events, null) == 2, "suite18: ready count");
    assert(events[0].revents == 0 and events[1].revents == posix.POLLOUT and events[2].revents == 0 and events[3].revents == posix.POLLNVAL, "suite18: selection");
    assert(api.syscall6(posix.Sys.ppoll, 0, 65, 0, 0, 0, 0) == neg(.EINVAL), "suite18: array limit");
    assert(api.syscall6(posix.Sys.ppoll, 0, 1, 0, 0, 0, 0) == neg(.EFAULT), "suite18: null array");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 1, 0, 0, 0) == neg(.EFAULT), "suite18: bad timeout");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 0, 1, 8, 0) == neg(.EFAULT), "suite18: signal mask");
    assert(api.syscall6(posix.Sys.ppoll, 0, 0, 0, 1, 4, 0) == neg(.EINVAL), "suite18: signal mask size");
    assert(api.ppoll(&events, &.{ .tv_nsec = -1 }) == neg(.EINVAL), "suite18: negative timeout");
    const zero: posix.Timespec = .{};
    assert(api.syscall6(posix.Sys.ppoll, @intFromPtr(ro_sentinel.ptr), 1, @intFromPtr(&zero), 0, 0, 0) == neg(.EFAULT), "suite18: read-only revents");
    var start: posix.Timespec = .{};
    var stop: posix.Timespec = .{};
    assert(api.clockGettime(posix.CLOCK_MONOTONIC, &start) == 0, "suite18: start clock");
    assert(api.poll(events[0..1], 15) == 0 and api.poll(events[0..0], 1) == 0, "suite18: timeout");
    assert(api.clockGettime(posix.CLOCK_MONOTONIC, &stop) == 0, "suite18: stop clock");
    assert((stop.tv_sec - start.tv_sec) * 1_000_000_000 + stop.tv_nsec - start.tv_nsec >= 16_000_000, "suite18: early timeout");
    var page: [4096]u8 = @splat(0x71);
    assert(api.read(reader, &page) == neg(.EAGAIN), "suite18: empty pipe");
    assert(api.write(writer, &page) == page.len and api.write(writer, "x") == neg(.EAGAIN), "suite18: full pipe");
    assert(api.poll(&events, 0) == 3 and events[1].revents == 0 and events[4].revents == posix.POLLIN, "suite18: duplicate readiness");
    assert(api.close(writer) == 0 and api.poll(&events, 0) == 4, "suite18: close writer");
    assert(events[0].revents == posix.POLLIN | posix.POLLHUP and events[1].revents == posix.POLLNVAL, "suite18: buffered hangup");
    assert(api.read(alias, &page) == page.len and api.read(reader, &page) == 0, "suite18: pipe EOF");
    assert(api.poll(events[0..1], 0) == 1 and events[0].revents == posix.POLLHUP, "suite18: drained hangup");
    assert(api.close(reader) == 0 and api.close(alias) == 0, "suite18: cleanup");
    cater.io.writeAll(1, passed(18) ++ "Descriptor readiness (flags, pipes, deadlines, faults and hangups)\n");
}

fn socketError(fd: i32) u32 {
    var value: u32 = 0xffff;
    var len: u32 = @sizeOf(u32);
    assert(cater.posix.getsockopt(fd, posix.SOL_SOCKET, posix.SO_ERROR, mem.asBytes(&value), &len) == 0 and len == 4, "suite19: SO_ERROR");
    return value;
}

fn checkAsyncOpen() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    // An unused on-link address in both isolated QEMU subnets never answers ARP.
    const unreachable_peer = posix.SockAddrIn.init((network.tcpFixture().addressValue() & 0xffffff00) | 200, 53535);
    for (0..2) |attempt| {
        const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_NONBLOCK, 0));
        assert(api.connect(fd, &unreachable_peer) == neg(.EINPROGRESS), "suite19: deferred connect");
        assert(api.connect(fd, &unreachable_peer) == neg(.EALREADY), "suite19: duplicate pending open");
        if (attempt != 0) {
            assert(network.waitReady(fd, 0) == posix.POLLERR | posix.POLLHUP, "suite19: async failure");
            var size: u32 = 4;
            assert(api.syscall6(posix.Sys.getsockopt, @intCast(fd), posix.SOL_SOCKET, posix.SO_ERROR, 0, @intFromPtr(&size), 0) == neg(.EFAULT), "suite19: SO_ERROR copy fault");
            assert(network.waitReady(fd, 0) == posix.POLLERR | posix.POLLHUP, "suite19: lost error on copy fault");
            assert(socketError(fd) == @backingInt(posix.Errno.ETIMEDOUT) and socketError(fd) == 0, "suite19: consume pending error once");
            assert(network.waitReady(fd, 0) == posix.POLLHUP, "suite19: error cleared");
        }
        assert(api.close(fd) == 0, "suite19: cancel or release open");
    }
    waitForCleanup();
}

fn checkAsyncTcp() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const fd = network.openStream();
    const alias: i32 = @intCast(api.fcntl(fd, posix.F_DUPFD, 10));
    assert(alias == 10 and api.fcntl(alias, posix.F_GETFD, 0) == 0, "suite19: duplicate socket");
    const pid = api.fork();
    assert(pid >= 0, "suite19: fork flags");
    if (pid == 0) {
        if (api.fcntl(alias, posix.F_SETFL, posix.O_RDWR | posix.O_NONBLOCK) != 0) api.exitGroup(1);
        api.exitGroup(0);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite19: shared flags");
    assert(api.fcntl(fd, posix.F_GETFL, 0) == posix.O_RDWR | posix.O_NONBLOCK, "suite19: flag sharing across fork");
    assert(api.connect(fd, &network.tcpFixture()) == neg(.EINPROGRESS), "suite19: start TCP");
    assert(network.waitReady(alias, posix.POLLOUT) == posix.POLLOUT and socketError(alias) == 0, "suite19: finish TCP");
    assert(api.close(fd) == 0, "suite19: retain alias");
    var payload: [3001]u8 = undefined;
    assert(api.read(alias, &payload) == neg(.EAGAIN), "suite19: idle TCP");
    for (&payload, 0..) |*b, i| b.* = @intCast(i % 251);
    var sent: usize = 0;
    while (sent < payload.len) {
        const n = api.write(alias, payload[sent..]);
        if (n == neg(.EAGAIN)) {
            assert(network.waitReady(alias, posix.POLLOUT) == posix.POLLOUT, "suite19: writable again");
            continue;
        }
        assert(n > 0 and n <= payload.len - sent, "suite19: write progress");
        sent += @intCast(n);
    }
    assert(api.shutdown(alias, posix.SHUT_WR) == 0 and api.write(alias, "x") == neg(.EPIPE), "suite19: deferred FIN");
    var count: usize = 0;
    var buf: [800]u8 = undefined;
    while (true) {
        const mask = network.waitReady(alias, posix.POLLIN | posix.POLLRDHUP);
        assert(mask & posix.POLLIN != 0, "suite19: read readiness");
        const n = api.read(alias, &buf);
        if (n == 0) {
            assert(mask & (posix.POLLRDHUP | posix.POLLHUP) == posix.POLLRDHUP | posix.POLLHUP, "suite19: stream hangup");
            break;
        }
        assert(n > 0, "suite19: read");
        for (buf[0..@intCast(n)]) |byte| {
            assert(byte == payload[count % payload.len], "suite19: corrupt stream");
            count += 1;
        }
    }
    assert(count == 2 * payload.len and api.close(alias) == 0, "suite19: complete reply");
    waitForCleanup();
}

fn checkMixedPoll(udp: i32) void {
    const api = cater.posix;
    var pipes: [2]i32 = undefined;
    assert(api.pipe2(&pipes, 0) == 0, "suite19: mixed pipe");
    const file: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    assert(file >= 0, "suite19: mixed file");
    var events: [64]posix.PollFd = @splat(.{});
    events[0] = .{ .fd = file, .events = posix.POLLIN };
    events[1] = .{ .fd = 1, .events = posix.POLLOUT };
    events[2] = .{ .fd = pipes[0], .events = posix.POLLIN };
    events[63] = .{ .fd = udp, .events = posix.POLLIN };
    assert(api.poll(&events, 0) == 3, "suite19: mixed ready count");
    assert(events[0].revents == posix.POLLIN and events[1].revents == posix.POLLOUT and events[2].revents == 0 and events[63].revents == posix.POLLIN, "suite19: mixed results");
    assert(api.close(pipes[0]) == 0 and network.waitReady(pipes[1], 0) == posix.POLLERR, "suite19: pipe reader gone");
    assert(api.close(pipes[1]) == 0 and api.close(file) == 0, "suite19: mixed cleanup");
}

/// Exercise nonblocking.
pub fn checkNonblocking() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    checkAsyncOpen();
    checkAsyncTcp();
    const fd: i32 = @intCast(api.socket(posix.AF_INET, posix.SOCK_DGRAM | posix.SOCK_NONBLOCK, 0));
    var buf: [2]u8 = undefined;
    assert(api.recvfrom(fd, &buf, 0, null) == neg(.EAGAIN) and api.read(fd, &buf) == neg(.EAGAIN), "suite19: idle UDP");
    const peer = network.tcpFixture();
    var rc = api.sendto(fd, "", posix.MSG_DONTWAIT, &peer);
    if (rc == neg(.EAGAIN)) {
        assert(network.waitReady(fd, posix.POLLOUT) == posix.POLLOUT, "suite19: UDP ARP");
        rc = api.sendto(fd, "", 0, &peer);
    }
    assert(rc == 0 and network.waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite19: zero byte packet");
    checkMixedPoll(fd);
    const set = network.watchReadEdge(fd);
    assert(api.recvfrom(fd, &buf, posix.MSG_PEEK, null) == 0 and network.waitReady(fd, posix.POLLIN) == posix.POLLIN, "suite19: peek readiness");
    network.checkPeekEdge(set, "suite19: UDP peek raised an extra read edge");
    assert(api.read(fd, &buf) == 0 and api.recvfrom(fd, &buf, 0, null) == neg(.EAGAIN), "suite19: UDP drained");
    assert(api.close(fd) == 0, "suite19: close UDP");
    waitForCleanup();
    cater.io.writeAll(1, passed(19) ++ "Nonblocking sockets (connect, SO_ERROR, short writes, EOF and UDP)\n");
}

/// Exercise event server.
pub fn checkEventServer() void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "suite20: fork");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "echod", "2222", "3", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/echod", &argv, &envp);
        api.exitGroup(127);
    }
    network.waitForListener(0, 8);
    network.finishClients(network.startClients("POLL"));
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite20: server exit");
    waitForCleanup();
    cater.io.writeAll(1, passed(20) ++ "Event-driven echo (idle peer, binary echo and slot reuse)\n");
}

/// Exercise wakeups.
pub fn checkWakeups() void {
    const api = cater.posix;
    const udp = network.openUdp(0);
    assert(api.connect(udp, &network.udpFixture()) == 0, "suite27: connect");
    var pipe: [2]i32 = undefined;
    var noise: [2]i32 = undefined;
    assert(api.pipe2(&pipe, 0) == 0 and api.pipe2(&noise, 0) == 0, "suite27: pipes");
    const alias: i32 = @intCast(api.dup(pipe[0]));
    const worker = api.fork();
    assert(worker >= 0, "suite27: fork");
    if (worker == 0) {
        _ = api.nanosleep(&.{ .tv_nsec = 30_000_000 });
        if (api.write(noise[1], "x") != 1) api.exitGroup(1);
        api.exitGroup(0);
    }
    var set: [64]posix.PollFd = @splat(.{ .fd = udp, .events = posix.POLLIN });
    set[0].fd = 0;
    set[1].fd = pipe[0];
    set[2].fd = alias;
    var before: native.IoStats = .{};
    var after: native.IoStats = .{};
    assert(api.syscall1(native.Sys.io_stats, 0) == posix.negErrno(.EFAULT), "suite27: bad counters");
    assert(cater.native.ioStats(&before) == 0 and api.poll(&set, 120) == 0, "suite27: quiet deadline");
    assert(cater.native.ioStats(&after) == 0, "suite27: counters");
    cater.io.print("[UTEST] idle 120 ms, 64 fds, scans={d} sleeps={d} signals={d} timeouts={d}\n", .{
        after.scans - before.scans, after.sleeps - before.sleeps, after.notifications - before.notifications, after.timeouts - before.timeouts,
    });
    assert(after.scans == before.scans + 2 and after.sleeps == before.sleeps + 1 and after.timeouts == before.timeouts + 1 and after.notifications == before.notifications, "suite27: unnecessary wake");
    var status: i32 = 0;
    assert(api.wait4(@intCast(worker), &status, 0) == worker and status == 0, "suite27: noise");
    var unrelated: [1]u8 = undefined;
    assert(api.read(noise[0], &unrelated) == 1 and unrelated[0] == 'x', "suite27: unrelated data");
    assert(api.close(noise[0]) == 0 and api.close(noise[1]) == 0, "suite27: noise cleanup");

    const child = api.fork();
    assert(child >= 0, "suite27: fork writer");
    if (child == 0) {
        _ = api.nanosleep(&.{ .tv_nsec = 25_000_000 });
        if (api.write(pipe[1], "w") != 1 or api.close(pipe[1]) != 0) api.exitGroup(1);
        _ = api.nanosleep(&.{ .tv_nsec = 25_000_000 });
        if (api.shutdown(udp, posix.SHUT_RD) != 0) api.exitGroup(2);
        api.exitGroup(0);
    }
    assert(api.close(pipe[1]) == 0, "suite27: release writer");
    assert(api.poll(set[1..3], 2000) == 2 and set[1].revents & posix.POLLIN != 0 and set[2].revents & posix.POLLIN != 0, "suite27: both aliases");
    var buf: [1]u8 = undefined;
    assert(api.read(alias, &buf) == 1 and buf[0] == 'w', "suite27: read alias");
    assert(api.poll(set[1..3], 2000) == 2 and set[1].revents == posix.POLLHUP and set[2].revents == posix.POLLHUP, "suite27: final close");
    assert(api.setReceiveTimeout(udp, 2000000) == 0 and api.recv(udp, &buf, 0) == 0, "suite27: shared shutdown");
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "suite27: worker exit");
    assert(api.close(pipe[0]) == 0 and api.close(alias) == 0 and api.close(udp) == 0, "suite27: cleanup");
    assert(api.poll(set[0..0], 5) == 0, "suite27: cancelled deadlines");
    cater.io.writeAll(1, passed(27) ++ "Event waits (idle, unrelated traffic, aliases, close and shutdown)\n");
}

/// Exercise mixed.
pub fn checkMixed() void {
    const api = cater.posix;
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, posix.O_CLOEXEC) == 0, "suite29: control pipe");
    const pid = api.fork();
    assert(pid >= 0, "suite29: fork");
    if (pid == 0) {
        if (api.dup3(pipe[0], 0, 0) != 0) api.exitGroup(126);
        const argv = [_:null]?[*:0]const u8{ "muxd", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/muxd", &argv, &envp);
        api.exitGroup(127);
    }
    assert(api.close(pipe[0]) == 0, "suite29: release reader");
    network.waitForListener(0, 8);
    _ = waitUdp(2223, .udp_bound, 0);
    network.finishClients(network.startClients("MUX"));
    assert(api.write(pipe[1], "q") == 1 and api.close(pipe[1]) == 0, "suite29: drain");
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite29: service exit");
    waitForCleanup();
    cater.io.writeAll(1, passed(29) ++ "Mixed echo (slow reader, TCP, UDP and pipe control)\n");
}
