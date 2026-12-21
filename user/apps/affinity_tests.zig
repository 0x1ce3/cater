//! Userspace placement tests. All affinity changes target disposable
//! children. Snapshot and signal waits are bounded by the child alarm.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const native = cater.native;
const p = cater.abi.posix;
const abi = cater.abi.native;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;

fn collect(child: i64) void {
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "affinity: child exit");
}

fn snapshot(pid: u32) abi.ThreadInfo {
    var row: [1]abi.ThreadInfo = undefined;
    assert(native.threads(pid, &row) == 1, "affinity: sample");
    return row[0];
}

fn inspect() void {
    var none: [0]abi.ThreadInfo = .{};
    assert(native.threads(0, &none) == 0, "affinity: zero capacity");
    assert(native.threads(0x7fffffff, &none) == p.negErrno(.ESRCH), "affinity: unknown PID");
    assert(api.syscall3(abi.Sys.threads, 0, 1, 1) == p.negErrno(.EFAULT), "affinity: copy fault");
    const before = snapshot(0);
    assert(before.pid == api.getpid() and before.tid == api.gettid(), "affinity: identity");
    assert(before.state == .running and before.allowed == 15 and before.cpu < 4, "affinity: initial placement");
    const target = (before.cpu + 1) % 4;
    const mask = @as(u64, 1) << @intCast(target);
    assert(api.setAffinity(0, 0) == p.negErrno(.EINVAL), "affinity: empty mask");
    assert(api.setAffinity(before.tid, mask) == 0, "affinity: self");
    const after = snapshot(before.pid);
    assert(after.allowed == mask and after.cpu == target, "affinity: assigned");
    assert(after.migrations == before.migrations + 1 and after.involuntary > before.involuntary, "affinity: migration counters");
    assert(after.user_us >= before.user_us and after.system_us >= before.system_us, "affinity: runtime");
    assert(api.setAffinity(0, mask) == 0 and snapshot(0).migrations == after.migrations, "affinity: idempotent assignment");

    const child = native.processSpawn("/bin/busybox", &.{ "busybox", "sh", "-c", "kill -STOP $$" }, &.{});
    assert(child > 0, "affinity: native spawn");
    const pid: u32 = @intCast(child);
    var stopped: p.SigInfo = undefined;
    assert(api.waitid(p.P_PID, pid, &stopped, p.WSTOPPED) == 0 and stopped.value == p.SIGSTOP, "affinity: stopped child");
    const live = snapshot(pid);
    assert(live.pid == pid and live.tid == pid and live.allowed == mask and live.cpu == target, "affinity: native inheritance");
    assert(api.kill(pid, p.SIGCONT) == 0, "affinity: resume child");
    assert(api.waitidUsage(p.P_PID, pid, null, p.WEXITED | p.WNOWAIT, null) == 0, "affinity: wait for exit");
    var row: [1]abi.ThreadInfo = undefined;
    assert(native.threads(pid, &row) == 0, "affinity: zombie");
    collect(child);
    assert(native.threads(pid, &row) == p.negErrno(.ESRCH), "affinity: reaped");
}

fn spin(arg: usize) usize {
    const gate: *u32 = @ptrFromInt(arg);
    if (api.setAffinity(0, 2) != 0) return 1;
    @atomicStore(u32, gate, 1, .release);
    // No further syscalls until the parent has observed the move. Only
    // interrupts can take this worker back to the scheduler.
    while (@atomicLoad(u32, gate, .acquire) == 1) {}
    var cpu: u32 = 0;
    return @intFromBool(api.getcpu(&cpu) != 0 or cpu != 3);
}

fn checkRemote() void {
    var channel: [2]i32 = undefined;
    assert(api.pipe2(&channel, 0) == 0, "affinity: pipe");
    const child = api.fork();
    assert(child >= 0, "affinity: remote fork");
    if (child == 0) {
        _ = api.alarm(15);
        _ = api.close(channel[1]);
        assert(api.setAffinity(0, 1) == 0, "affinity: leader");
        var gate: u32 = 0;
        var worker: cater.Thread = .{};
        worker.start(spin, @intFromPtr(&gate)) catch api.exitGroup(1);
        while (@atomicLoad(u32, &gate, .acquire) == 0) _ = api.schedYield();
        var token: [1]u8 = undefined;
        assert(api.read(channel[0], &token) == 1 and token[0] == 'g', "affinity: resume reader");
        @atomicStore(u32, &gate, 2, .release);
        const result = worker.join() catch api.exitGroup(2);
        assert(result == 0 and snapshot(0).cpu == 3, "affinity: both moved");
        api.exitGroup(0);
    }
    _ = api.close(channel[0]);
    const pid: u32 = @intCast(child);
    var rows: [2]abi.ThreadInfo = undefined;
    const worker = while (true) {
        const n = native.threads(pid, &rows);
        assert(n > 0, "affinity: remote task lifetime");
        if (n == 2) {
            const task = if (rows[0].tid == pid) rows[1] else rows[0];
            const leader = if (rows[0].tid == pid) rows[0] else rows[1];
            if (task.allowed == 2 and task.cpu == 1 and (leader.state == .waiting_io or leader.state == .blocked)) break task;
        }
        _ = api.schedYield();
    };
    assert(native.threads(pid, rows[0..1]) == 1, "affinity: short snapshot");
    var buf: [16]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&buf, "{d}", .{pid}, 0) catch unreachable;
    support.tool(&.{ "/bin/taskset", "-apc", "3", target.ptr }, 0, "new affinity list: 3");
    while (true) {
        assert(native.threads(pid, &rows) == 2, "affinity: remote live snapshot");
        const task = if (rows[0].tid == worker.tid) rows[0] else rows[1];
        assert(rows[0].allowed == 8 and rows[1].allowed == 8, "affinity: all threads");
        if (task.cpu == 3 and task.migrations > worker.migrations) break;
        _ = api.schedYield();
    }
    assert(api.write(channel[1], "g") == 1 and api.close(channel[1]) == 0, "affinity: release child");
    collect(child);
}

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

/// Verify placement across both ABIs, musl runtimes and taskset programs.
pub fn run() void {
    const child = api.fork();
    assert(child >= 0, "affinity: SDK fork");
    if (child == 0) {
        _ = api.alarm(15);
        inspect();
        api.exitGroup(0);
    }
    collect(child);
    cater.io.writeAll(1, passed(105) ++ "Affinity SDK, task snapshots, native spawn, counters and reap\n");
    checkRemote();
    cater.io.writeAll(1, passed(106) ++ "Group affinity, interrupted user loops, sleeping readers and taskset -a\n");
    probe("--affinity", "musl CPU affinity passed\n");
    cater.io.writeAll(1, passed(107) ++ "Linux affinity, sparse sets, invalid masks, pthreads, fork, vfork and exec\n");
    probe("--migrate", "musl concurrent CPU migration passed\n");
    cater.io.writeAll(1, passed(108) ++ "Concurrent migrations, TLS, floating point, CPU clocks and directed timers\n");
    probe("--remote-affinity", "musl remote CPU affinity passed\n");
    probe("--affinity-race", "musl concurrent affinity updates passed\n");
    cater.io.writeAll(1, passed(109) ++ "Remote affinity, running threads, blocked I/O, racing writers, deadlines and stops\n");
    support.tool(&.{ "/bin/taskset", "-c", "1", "threads", "1" }, 0, "Joined 1 worker on 1 CPU");
    support.tool(&.{ "/bin/taskset", "-pc", "0" }, 0, "current affinity list: 0-3");
    support.tool(&.{ "/bin/taskset", "-p", "0x82", "0" }, 0, "new affinity mask: 2");
    support.tool(&.{ "/bin/taskset", "-c", "0-3:2", "threads", "8" }, 0, "Joined 8 workers on 2 CPUs");
    support.tool(&.{ "/bin/busybox", "taskset", "-c", "2", "threads", "4" }, 0, "Joined 4 workers on 1 CPU");
    support.tool(&.{ "/bin/taskset", "-c", "2-0", "echo" }, 2, "usage: taskset");
    support.tool(&.{ "/bin/taskset", "80", "echo" }, 1, "no eligible CPU");
    support.tool(&.{ "/bin/taskset", "-p", "2147483647" }, 1, "task not found");
    support.tool(&.{ "/bin/taskset", "f", "/missing-program" }, 127, "cannot run");
    support.tool(&.{ "/bin/ps", "-L", "-t", "-p", "0" }, 0, "MASK  MOVES");
    support.tool(&.{ "/bin/dynamic-test", "--unknown" }, 2, "unknown probe");
    cater.io.writeAll(1, passed(110) ++ "Affinity commands, masks, ranges, diagnostics, ps -L and BusyBox taskset\n");
}
