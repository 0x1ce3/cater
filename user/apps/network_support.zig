//! Userspace IPv4 test helpers. Only the parent owns child exit records.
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
        if (cater.native.netEndpoints(&records) == 0) return;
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

/// Exercise the same network contract on the static and dynamic musl builds.
pub fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path| {
        @import("test_support.zig").captureTool(&.{ path, flag }, null, 0, expected, true);
        waitForCleanup();
    }
}
