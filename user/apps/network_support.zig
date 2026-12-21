//! Userspace network test helpers. Only the parent owns child exit records.
//! Observe kernel endpoint snapshots across deferred socket reclamation.

const cater = @import("cater");
const native = cater.abi.native;
const assert = @import("test_support.zig").assert;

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
        @import("test_support.zig").captureTool(&.{ path, flag }, null, 0, expected, true);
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
        const api = cater.posix;
        var pipe: [2]i32 = undefined;
        assert(api.pipe2(&pipe, cater.abi.posix.O_CLOEXEC) == 0, "network: listener pipe");
        const pid = api.fork();
        assert(pid >= 0, "network: fork listener");
        if (pid == 0) {
            if (input) |fd| {
                if (api.dup3(fd, 0, 0) != 0) api.exitGroup(126);
            }
            if (api.dup3(pipe[1], 1, 0) != 1 or api.dup3(pipe[1], 2, 0) != 2) api.exitGroup(126);
            const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
            _ = api.execve(argv[0].?, argv.ptr, &envp);
            api.exitGroup(127);
        }
        _ = api.close(pipe[1]);
        return .{ .pid = @intCast(pid), .output = pipe[0] };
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
        const mem = @import("std").mem;
        assert(mem.indexOf(u8, buf[0..len], metadata) != null and mem.endsWith(u8, buf[0..len], payload), "network: listener output");
        waitForCleanup();
    }
};
