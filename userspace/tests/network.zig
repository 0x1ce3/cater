//! Userspace network test helpers. Only the parent owns child exit records.
//! Observe kernel endpoint snapshots across deferred socket reclamation.

const cater = @import("cater");
const posix = cater.abi.posix;
const mem = @import("std").mem;
const native = cater.abi.native;
const assert = @import("support.zig").assert;

/// Print all endpoints before a failed wait.
pub fn showNetstat() void {
    runNetstat(false);
}

/// Check the basic or extended transport view.
pub fn runNetstat(details: bool) void {
    const api = cater.posix;
    const pid = api.fork();
    assert(pid >= 0, "network: fork netstat");
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "netstat", if (details) "-t" else null, null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/bin", null };
        _ = api.execve("/bin/netstat", &argv, &envp);
        api.exitGroup(127);
    }
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "network: netstat");
}

/// Wait for the worker to retire all connections and port reservations.
pub fn waitForCleanup() void {
    var records: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..300) |_| {
        var udp6: [1]native.Udp6Info = undefined;
        var tcp6: [1]native.Tcp6Info = undefined;
        if (cater.native.netEndpoints(&records) == 0 and cater.native.udp6Info(&udp6) == 0 and
            cater.native.tcp6Info(&tcp6) == 0) return;
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "network: deferred cleanup");
}

/// Wait for a listening port or for a datagram queue to report drops.
pub fn waitForEndpoint(port: u16, state: native.EndpointState, drops: u16) native.EndpointInfo {
    var rows: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..200) |_| {
        const count = cater.native.netEndpoints(&rows);
        assert(count >= 0, "network: snapshot");
        for (rows[0..@intCast(count)]) |row| {
            if (row.local_port == port and row.state == state and row.udp_drops >= drops) return row;
        }
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "network: missing endpoint or drop");
    unreachable;
}

/// Wait for a live IPv6 listener without racing a freshly execed service.
pub fn waitForEndpoint6(port: u16, datagram: bool) void {
    for (0..300) |_| {
        if (datagram) {
            var rows: [native.udp6_capacity]native.Udp6Info = undefined;
            const count = cater.native.udp6Info(&rows);
            assert(count >= 0, "network: datagram snapshot");
            for (rows[0..@intCast(count)]) |row| if (row.port == port) return;
        } else {
            var rows: [native.tcp6_capacity]native.Tcp6Info = undefined;
            const count = cater.native.tcp6Info(&rows);
            assert(count >= 0, "network: listener snapshot");
            for (rows[0..@intCast(count)]) |row| if (row.port == port and row.state == .listen) return;
        }
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    assert(false, "network: server start");
}

/// Exercise the same network contract on the static and dynamic musl builds.
pub fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path| {
        @import("support.zig").captureTool(&.{ path, flag }, null, 0, expected, true);
        waitForCleanup();
    }
}

/// Capture a listener while other commands inspect and send to its port.
/// The test parent retains the pipe and the only waitable child reference.
pub const Listener = struct {
    pid: i32,
    output: i32,

    /// Redirect both streams so that diagnostics survive a failed command.
    pub fn start(argv: [:null]const ?[*:0]const u8) Listener {
        return startWithInput(argv, null);
    }

    /// Borrow a close-on-exec pipe so the parent can request a drain.
    pub fn startWithInput(argv: [:null]const ?[*:0]const u8, input: ?i32) Listener {
        const child = @import("command.zig").Child.startWithInput(argv, input);
        return .{ .pid = child.pid, .output = child.fd };
    }

    /// Wait for a bounded result and check both the metadata and the body.
    pub fn finish(self: Listener, metadata: []const u8, payload: []const u8) void {
        const api = cater.posix;
        var buf: [512]u8 = undefined;
        var len: usize = 0;
        while (len < buf.len) {
            const n = api.read(self.output, buf[len..]);
            assert(n >= 0, "network: capture listener");
            if (n == 0) break;
            len += @intCast(n);
        }
        _ = api.close(self.output);
        var status: i32 = -1;
        assert(api.wait4(self.pid, &status, 0) == self.pid and status == 0, "network: listener exit");
        assert(mem.indexOf(u8, buf[0..len], metadata) != null and mem.endsWith(u8, buf[0..len], payload), "network: listener output");
        waitForCleanup();
    }
};

/// Open a close-on-exec IPv4 datagram socket.
pub fn openUdp(protocol: u32) i32 {
    const fd = cater.posix.socket(posix.AF_INET, posix.SOCK_DGRAM | posix.SOCK_CLOEXEC, protocol);
    assert(fd >= 3, "suite13: socket");
    return @intCast(fd);
}

/// Open a close-on-exec TCP socket.
pub fn openStream() i32 {
    const fd = cater.posix.socket(posix.AF_INET, posix.SOCK_STREAM | posix.SOCK_CLOEXEC, 0);
    assert(fd >= 3, "TCP: open socket");
    return @intCast(fd);
}

/// Resolve the host TCP peer on the current subnet.
pub fn tcpFixture() posix.SockAddrIn {
    var info: native.NetInfo = .{};
    assert(cater.native.netInfo(&info) == 0, "TCP: no interface");
    return posix.SockAddrIn.init(info.gateway, 53535);
}

/// Request inbound traffic on a dedicated control stream.
pub fn startClients(request: []const u8) i32 {
    const api = cater.posix;
    const fd = openStream();
    assert(api.connect(fd, &tcpFixture()) == 0, "inbound: control connect");
    assert(api.write(fd, request) == request.len and api.shutdown(fd, posix.SHUT_WR) == 0, "inbound: control send");
    return fd;
}

/// Check the host reply and close the control stream.
pub fn finishClients(fd: i32) void {
    const api = cater.posix;
    var reply: [8]u8 = undefined;
    var used: usize = 0;
    while (used < reply.len) {
        const n = api.read(fd, reply[used..]);
        assert(n >= 0, "inbound: control read");
        if (n == 0) break;
        used += @intCast(n);
    }
    assert(mem.eql(u8, reply[0..used], "OK") and api.close(fd) == 0, "inbound: host verification");
}

/// Wait for the expected ready queue and backlog.
pub fn waitForListener(ready: usize, capacity: usize) void {
    var rows: [native.endpoint_capacity]native.EndpointInfo = undefined;
    for (0..400) |_| {
        const n = cater.native.netEndpoints(&rows);
        assert(n >= 0, "inbound: endpoint query");
        for (rows[0..@intCast(n)]) |row| {
            if (row.state == .listen and row.local_port == 2222 and row.rx_bytes == ready and row.tx_bytes == capacity) return;
        }
        _ = cater.posix.nanosleep(&.{ .tv_nsec = 10_000_000 });
    }
    showNetstat();
    assert(false, "inbound: listener state");
}

/// Poll a single descriptor with a bounded deadline.
pub fn waitReady(fd: i32, interest: u16) u16 {
    var item = [_]posix.PollFd{.{ .fd = fd, .events = interest }};
    assert(cater.posix.poll(&item, 5000) == 1, "suite19: readiness deadline");
    return item[0].revents;
}

/// Consume the first readable edge and retain the epoll descriptor.
pub fn watchReadEdge(fd: i32) i32 {
    const api = cater.posix;
    const set: i32 = @intCast(api.epollCreate1(posix.O_CLOEXEC));
    const interest = posix.EpollEvent{ .events = posix.POLLIN | posix.EPOLLET };
    assert(set >= 0 and api.epollCtl(set, posix.EPOLL_CTL_ADD, fd, &interest) == 0, "read edge: add");
    var result: [1]posix.EpollEvent = undefined;
    assert(api.epollWait(set, &result, 0) == 1 and result[0].events == posix.POLLIN, "read edge: missing data");
    return set;
}

/// Verify that peeking caused no new read edge, then close epoll.
pub fn checkPeekEdge(set: i32, message: []const u8) void {
    var result: [1]posix.EpollEvent = undefined;
    assert(cater.posix.epollWait(set, &result, 0) == 0, message);
    assert(cater.posix.close(set) == 0, "read edge: close");
}

/// Resolve the host UDP peer on the current subnet.
pub fn udpFixture() posix.SockAddrIn {
    return posix.SockAddrIn.init(tcpFixture().addressValue(), 53536);
}
