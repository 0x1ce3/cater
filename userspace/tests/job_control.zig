//! Userspace job control integration checks. These run under PID 1 and
//! explicitly collect each adopted worker before starting the next case.

const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const support = @import("support.zig");
const assert = support.assert;
const passed = support.passed;
const api = cater.posix;
const p = cater.abi.posix;
const native = cater.abi.native;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, option }, null, 0, expected, true);
}

/// Check Linux and SDK process management, then installed commands.
pub fn run() void {
    both("--groups", "musl process groups passed\n");
    cater.io.writeAll(1, passed(70) ++ "Process groups, sessions, fork and exec permissions\n");
    both("--waitid", "musl child waits passed\n");
    cater.io.writeAll(1, passed(71) ++ "Child waits, group selection, stop, continue, peek and concurrent reaping\n");
    both("--job-signals", "musl group signals passed\n");
    adoption();
    cater.io.writeAll(1, passed(72) ++ "Group signals, leader exit, orphan adoption and resumption\n");
    snapshots();
    cater.io.writeAll(1, passed(73) ++ "Process snapshots, native spawn, stopped and zombie states\n");
    commands();
    cater.io.writeAll(1, passed(74) ++ "Session commands, process filters and launch status\n");
    deadlines();
    cater.io.writeAll(1, passed(75) ++ "Group deadlines, early leader exit, escalation and worker cleanup\n");
}

fn adoption() void {
    const parent = api.fork();
    assert(parent >= 0, "adopt: fork");
    if (parent == 0) {
        if (api.setsid() != api.getpid()) api.exitGroup(2);
        const worker = api.fork();
        if (worker < 0) api.exitGroup(3);
        if (worker == 0) {
            if (api.setpgid(0, 0) != 0) api.exitGroup(4);
            _ = api.kill(@intCast(api.getpid()), p.SIGSTOP);
            api.exitGroup(5);
        }
        var ready: p.SigInfo = undefined;
        if (api.waitid(p.P_PID, @intCast(worker), &ready, p.WSTOPPED) != 0 or ready.code != p.CLD_STOPPED) api.exitGroup(6);
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(parent), &status, 0) == parent and status == 0, "adopt: exit");
    var info: p.SigInfo = undefined;
    assert(api.waitid(p.P_ALL, 0, &info, p.WEXITED) == 0 and info.code == p.CLD_KILLED and info.value == p.SIGHUP, "adopt: orphaned worker");
}

fn inspect(pid: u32, state: native.ProcessState) void {
    var records: [native.process_capacity]native.ProcessInfo = undefined;
    const count = cater.native.processes(&records);
    assert(count >= 2 and count <= records.len, "ps: count");
    for (records[0..@intCast(count)]) |record| {
        if (record.pid != pid) continue;
        assert(record.ppid == 1 and record.sid == 1 and record.pgid == pid, "ps: identity");
        assert(record.state == state and record.threads == @intFromBool(state != .zombie), "ps: lifecycle");
        assert(std.mem.eql(u8, record.name[0..record.name_len], "utest"), "ps: name");
        return;
    }
    assert(false, "ps: missing child");
}

fn snapshots() void {
    assert(api.getsid(0) == 1 and api.getpgid(0) == 1, "ps: initial job");
    assert(api.setsid() == p.negErrno(.EPERM) and api.killpg(1, 0) == p.negErrno(.EINVAL), "ps: group one");
    var first: [1]native.ProcessInfo = undefined;
    assert(cater.native.processes(first[0..0]) == 0 and cater.native.processes(&first) == 1, "ps: bounds");
    assert(api.syscall2(native.Sys.processes, 1, 1) == p.negErrno(.EFAULT), "ps: bad user pointer");
    const child = api.fork();
    assert(child >= 0, "ps: fork");
    if (child == 0) {
        if (api.setpgid(0, 0) != 0) api.exitGroup(2);
        _ = api.kill(@intCast(api.getpid()), p.SIGSTOP);
        api.exitGroup(39);
    }
    const pid: u32 = @intCast(child);
    var info: p.SigInfo = undefined;
    assert(api.waitid(p.P_PID, pid, &info, p.WSTOPPED) == 0 and info.value == p.SIGSTOP, "ps: wait stop");
    inspect(pid, .stopped);
    assert(api.killpg(pid, p.SIGCONT) == 0, "ps: resume");
    assert(api.waitid(p.P_PGID, pid, &info, p.WEXITED | p.WNOWAIT) == 0 and info.value == 39, "ps: peek");
    inspect(pid, .zombie);
    assert(api.wait4(-@as(i32, @intCast(pid)), null, 0) == pid and api.getpgid(pid) == p.negErrno(.ESRCH), "ps: reap");

    const spawned = cater.native.processSpawn("/bin/echo", &.{"echo"}, &.{});
    assert(spawned > 0 and api.getpgid(@intCast(spawned)) == 1 and api.getsid(@intCast(spawned)) == 1, "ps: native inheritance");
    assert(api.setpgid(@intCast(spawned), 0) == p.negErrno(.EACCES), "ps: native exec boundary");
    assert(api.wait4(0, null, 0) == spawned, "ps: native wait");
}

fn commands() void {
    harness.tool(&.{ "/bin/ps", "-p", "1" }, 0, "running  utest");
    harness.tool(&.{ "/bin/ps", "-p", "0" }, 0, "running  ps");
    harness.tool(&.{ "/bin/ps", "-g", "0" }, 0, "running  utest");
    harness.tool(&.{ "/bin/ps", "-s", "999999" }, 1, "STATE");
    harness.tool(&.{ "/bin/ps", "-p", "-1" }, 2, "usage: ps");
    harness.tool(&.{ "/bin/setsid", "ps", "-s", "0" }, 0, "running  ps");
    harness.tool(&.{ "/bin/setsid", "-f", "-w", "busybox", "sh", "-c", "exit 27" }, 27, "");
    harness.tool(&.{ "/bin/setsid", "/etc/motd" }, 126, "cannot run");
    harness.tool(&.{ "/bin/setsid", "-w", "missing-app" }, 127, "cannot run");
    harness.tool(&.{ "/bin/setsid", "--" }, 2, "usage: setsid");
}

fn deadlines() void {
    harness.captureTool(&.{ "/bin/timeout", "-g", "2s", "cat" }, "group\n", 0, "group\n", true);
    harness.tool(&.{ "/bin/timeout", "--group", "--preserve-status", "-s", "KILL", "40ms", "busybox", "sleep", "2" }, 137, "");
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path| {
        // The shell exits on TERM while its worker ignores it. PID 1 must
        // observe KILL on that adopted worker after the grace period.
        harness.tool(&.{ "/bin/timeout", "-g", "-v", "-k", "60ms", "400ms", path, "sh", "-c", "(trap \"\" TERM; exec /bin/busybox sleep 5) & wait" }, 124, "sending signal 9 to group");
        var status: i32 = -1;
        assert(api.wait4(-1, &status, 0) > 0 and status == p.SIGKILL, "timeout: worker status");
        assert(api.wait4(-1, null, p.WNOHANG) == p.negErrno(.ECHILD), "timeout: stale child");
    }
}
