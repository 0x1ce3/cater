//! Userspace scheduling tests. Disposable processes contain priority
//! changes. The parent owns and reaps each externally controlled target.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const native = cater.native;
const p = cater.abi.posix;
const abi = cater.abi.native;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;

fn collect(child: i64) void {
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "scheduler: child exit");
}

fn check(pid: u32, policy: u32, nice: i8, reset: bool) void {
    var rows: [1]abi.ThreadInfo = undefined;
    assert(native.threads(pid, &rows) == 1, "scheduler: snapshot");
    const row = rows[0];
    assert(row.policy == policy and row.nice == nice and row.reset_on_fork == @intFromBool(reset), "scheduler: native settings");
    var attr: p.SchedAttr = undefined;
    assert(api.schedGetAttr(row.tid, &attr) == 0, "scheduler: read attributes");
    assert(attr.sched_nice == nice and attr.sched_policy == policy and attr.sched_flags == @intFromBool(reset), "scheduler: Linux settings");
}

fn inspect() void {
    _ = api.alarm(15);
    check(0, p.SCHED_OTHER, 0, false);
    assert(api.schedPriorityMin(p.SCHED_FIFO) == 1 and api.schedPriorityMax(p.SCHED_RR) == 99, "scheduler: range");
    var param: p.SchedParam = undefined;
    assert(api.schedGetParam(0, &param) == 0 and param.sched_priority == 0, "scheduler: priority");
    assert(api.schedSetParam(0, &param) == 0, "scheduler: keep policy");
    assert(api.schedSetScheduler(0, p.SCHED_IDLE, &param) == 0, "scheduler: idle");
    assert(api.schedGetScheduler(0) == p.SCHED_IDLE, "scheduler: policy");
    var slice: p.Timespec = undefined;
    assert(api.schedInterval(0, &slice) == 0 and slice.tv_sec == 0 and slice.tv_nsec == 10000000, "scheduler: quantum");
    assert(api.schedSetScheduler(0, p.SCHED_OTHER, &param) == p.negErrno(.EPERM), "scheduler: idle ceiling");
    assert(api.setrlimit(p.RLIMIT_NICE, &.{ .rlim_cur = 20, .rlim_max = 20 }) == 0, "scheduler: permit restoration");
    var value: i32 = -1;
    assert(api.setPriority(p.PRIO_PROCESS, 0, 12) == 0, "scheduler: lower");
    assert(api.getPriority(p.PRIO_PROCESS, 0, &value) == 0 and value == 12, "scheduler: nice");
    assert(api.schedSetAttr(0, .{ .sched_policy = p.SCHED_BATCH, .sched_nice = 5, .sched_flags = p.SCHED_FLAG_RESET_ON_FORK }) == 0, "scheduler: set attributes");
    check(0, p.SCHED_BATCH, 5, true);
    const child = native.processSpawn("/bin/busybox", &.{ "busybox", "sh", "-c", "kill -STOP $$" }, &.{});
    assert(child > 0, "scheduler: native spawn");
    const pid: u32 = @intCast(child);
    var stopped: p.SigInfo = undefined;
    assert(api.waitid(p.P_PID, pid, &stopped, p.WSTOPPED) == 0 and stopped.value == p.SIGSTOP, "scheduler: stopped");
    check(pid, p.SCHED_BATCH, 5, false);
    var buf: [16]u8 = undefined;
    const id = std.fmt.bufPrintSentinel(&buf, "{d}", .{pid}, 0) catch unreachable;
    tool(&.{ "/bin/renice", "8", "-p", id, "bad" }, 2, "usage: renice");
    check(pid, p.SCHED_BATCH, 5, false);
    tool(&.{ "/bin/renice", "-n", "8", "-p", id }, 0, "old priority 5, new priority 8");
    tool(&.{ "/bin/chrt", "-aop", "0", id }, 0, "new SCHED_OTHER priority 0 nice 8");
    check(pid, p.SCHED_OTHER, 8, false);
    check(0, p.SCHED_BATCH, 5, true);
    assert(api.kill(pid, p.SIGCONT) == 0, "scheduler: continue");
    collect(child);
    assert(api.schedGetScheduler(pid) == p.negErrno(.ESRCH), "scheduler: reaped");
}

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

fn commands() void {
    support.captureTool(&.{ "/bin/nice", "nice" }, null, 0, "10\n", true);
    support.captureTool(&.{ "/bin/prlimit", "--nice=20:", "nice", "-n", "8", "nice", "-n", "-8", "nice" }, null, 0, "0\n", true);
    tool(&.{ "/bin/nice", "-n", "-1", "nice" }, 1, "nice limit prevents raising priority");
    tool(&.{ "/bin/nice", "-n", "3", "/missing-program" }, 127, "cannot run");
    tool(&.{ "/bin/renice", "6", "-p", "0" }, 0, "old priority 0, new priority 6");
    tool(&.{ "/bin/renice", "0", "-g", "2147483647" }, 1, "no matching task");
    tool(&.{ "/bin/chrt", "-m" }, 0, "SCHED_RR 1..99");
    tool(&.{ "/bin/chrt", "-b", "0", "chrt", "-p", "0" }, 0, "SCHED_BATCH priority 0 nice 0 slice 50 ms");
    tool(&.{ "/bin/chrt", "-i", "0", "chrt", "-p", "0" }, 0, "SCHED_IDLE priority 0 nice 0 slice 10 ms");
    tool(&.{ "/bin/taskset", "2", "nice", "-n", "5", "chrt", "-bR", "0", "ps", "-L", "-t", "-p", "0" }, 0, "BATCH*  +5");
    tool(&.{ "/bin/chrt", "-rp", "2", "0" }, 1, "policy change requires permission");
    tool(&.{ "/bin/chrt", "-bi", "0", "nice" }, 2, "usage: chrt");
    tool(&.{ "/bin/busybox", "chrt", "-b", "0", "ps", "-L", "-p", "0" }, 0, "BATCH");
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path|
        support.captureTool(&.{ path, "nice", "-n", "7", "nice" }, null, 0, "7\n", true);
}

/// Exercise the SDK and both Linux runtimes in isolated child processes.
pub fn run() void {
    const child = api.fork();
    assert(child >= 0, "scheduler: SDK fork");
    if (child == 0) {
        inspect();
        api.exitGroup(0);
    }
    collect(child);
    check(0, p.SCHED_OTHER, 0, false);
    cater.io.writeAll(1, passed(111) ++ "Scheduling SDK, native inheritance, stopped targets and snapshots\n");
    probe("--sched", "musl scheduling policies passed\n");
    probe("--sched-attr", "musl extended scheduling attributes passed\n");
    cater.io.writeAll(1, passed(112) ++ "Linux scheduling policies, parameters, extended attributes and copy faults\n");
    probe("--priority", "musl nice limits and groups passed\n");
    cater.io.writeAll(1, passed(113) ++ "Nice ceilings, process groups, partial changes and stopped tasks\n");
    probe("--sched-life", "musl scheduling inheritance passed\n");
    probe("--sched-threads", "musl explicit and remote scheduling passed\n");
    cater.io.writeAll(1, passed(114) ++ "Scheduling inheritance, explicit pthreads, remote updates and exec\n");
    probe("--sched-shares", "musl weighted CPU shares passed\n");
    cater.io.writeAll(1, passed(115) ++ "Weighted CPU shares and reversed priorities on one hart\n");
    commands();
    cater.io.writeAll(1, passed(116) ++ "Scheduling commands, taskset, nice, renice, chrt, prlimit, ps and BusyBox\n");
}
