//! Userspace resource integration tests. Each Linux probe owns its
//! descendants. The SDK wait test consumes only the child created here.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;

fn probe(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, option }, null, 0, expected, true);
}

fn collected() p.Rusage {
    var children: p.Rusage = undefined;
    assert(api.getrusage(p.RUSAGE_CHILDREN, &children) == 0, "usage: children");
    return children;
}

fn checkWait() void {
    const initial = collected();
    const child = api.fork();
    assert(child >= 0, "usage: fork");
    if (child == 0) {
        if (api.kill(@intCast(api.getpid()), p.SIGSTOP) != 0) api.exitGroup(1);
        api.exitGroup(12);
    }
    const pid: u32 = @intCast(child);
    var info: p.SigInfo = undefined;
    var stopped: p.Rusage = undefined;
    assert(api.waitidUsage(p.P_PID, pid, &info, p.WSTOPPED, &stopped) == 0 and info.code == p.CLD_STOPPED, "usage: stop");
    assert(stopped.ru_maxrss > 0 and std.meta.eql(initial, collected()), "usage: stop preserved totals");
    assert(api.kill(pid, p.SIGCONT) == 0, "usage: resume");
    var peek: p.Rusage = undefined;
    assert(api.waitidUsage(p.P_PID, pid, null, p.WEXITED | p.WNOWAIT, &peek) == 0, "usage: peek");
    assert(std.meta.eql(initial, collected()), "usage: peek preserved totals");
    var result: p.Rusage = undefined;
    var status: i32 = 0;
    assert(api.wait4Usage(@intCast(child), &status, 0, &result) == child and status == 12 << 8, "usage: collect");
    assert(std.meta.eql(peek, result) and result.ru_nvcsw >= stopped.ru_nvcsw, "usage: frozen record");
    const end = collected();
    assert(end.ru_minflt == initial.ru_minflt + result.ru_minflt and end.ru_maxrss == @max(initial.ru_maxrss, result.ru_maxrss), "usage: counters");
}

/// Compare direct SDK calls, both libc runtimes and installed commands.
pub fn run() void {
    var ts: p.Timespec = undefined;
    assert(api.clockGetres(p.CLOCK_THREAD_CPUTIME_ID, &ts) == 0 and ts.tv_nsec == 1000, "usage: resolution");
    assert(api.clockGettime(p.CLOCK_PROCESS_CPUTIME_ID, &ts) == 0 and (ts.tv_sec > 0 or ts.tv_nsec > 0), "usage: process clock");
    probe("--cpu-clocks", "musl CPU clocks passed\n");
    cater.io.writeAll(1, passed(80) ++ "CPU clocks, dynamic IDs, sleeping, concurrent and retired threads\n");

    var ticks: p.Tms = undefined;
    const start = api.times(&ticks);
    assert(start >= 0 and api.times(null) >= start, "usage: elapsed ticks");
    probe("--usage", "musl resource usage passed\n");
    cater.io.writeAll(1, passed(81) ++ "Resource usage, peak resident memory, switches and clock ticks\n");

    checkWait();
    probe("--child-usage", "musl child usage passed\n");
    cater.io.writeAll(1, passed(82) ++ "Child usage, CoW, exec, wait records, signal times and descendants\n");

    support.tool(&.{ "/bin/time", "-v", "echo", "timed" }, 0, "peak RSS ");
    support.captureTool(&.{ "/bin/time", "-p", "--", "cat" }, "output\n", 0, "output\nreal ", false);
    support.tool(&.{ "/bin/time", "-v", "busybox", "sh", "-c", "exit 23" }, 23, "exit 23\n");
    support.tool(&.{ "/bin/time", "-v", "busybox", "sh", "-c", "kill -TERM $$" }, 143, "exit 143\n");
    support.tool(&.{ "/bin/time", "missing-command" }, 127, "cannot run missing-command");
    support.tool(&.{ "/bin/time", "-x" }, 2, "usage: time");
    support.tool(&.{ "/bin/ps", "-t", "-p", "0" }, 0, "CPU(ms)");
    cater.io.writeAll(1, passed(83) ++ "Command timing, process clocks, pipes, signals and status propagation\n");

    probe("--vfork", "musl vfork passed\n");
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path| {
        support.captureTool(&.{ path, "--vfork-orphan" }, null, 0, "musl vfork orphan passed\n", true);
        var status: i32 = 0;
        assert(api.wait4(-1, &status, 0) > 0 and status == 41 << 8, "vfork: adopted survivor");
        assert(api.wait4(-1, null, p.WNOHANG) == p.negErrno(.ECHILD), "vfork: no leftover child");
    }
    cater.io.writeAll(1, passed(84) ++ "Shared process images, vfork, parallel threads, file writeback and parent death\n");

    probe("--spawn", "musl spawn passed\n");
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path| {
        support.tool(&.{ path, "time", "-p", "busybox", "true" }, 0, "real ");
        support.tool(&.{ path, "time", "-v", "busybox", "false" }, 1, "Maximum resident set size");
    }
    cater.io.writeAll(1, passed(85) ++ "Program launch, posix_spawn actions and attributes, failed exec and BusyBox time\n");
}
