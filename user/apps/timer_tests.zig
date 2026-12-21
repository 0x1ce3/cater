//! Userspace timer integration tests. A separate process owns the SDK
//! alarms and signal mask so the harness never catches a stray expiry.

const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

fn sdk() u8 {
    const sig = p.SIGRTMIN + 4;
    const mask = p.signalBit(sig);
    if (api.sigprocmask(p.SIG_BLOCK, &mask, null) != 0) return 1;
    var old: p.ItimerVal = undefined;
    if (api.alarm(5) != 0 or api.getitimer(p.ITIMER_REAL, &old) != 0 or old.value.tv_sec == 0) return 2;
    if (api.alarm(0) != 5 or api.setitimer(p.ITIMER_REAL, null, &old) != 0 or old.value.tv_sec != 0) return 3;
    var id: u32 = undefined;
    const cookie = 0x1234_5678_9abc_def0;
    if (api.timerCreate(p.CLOCK_MONOTONIC, &.{ .signo = sig, .value = cookie }, &id) != 0) return 4;
    if (api.timerSettime(id, p.TIMER_ABSTIME, &.{ .value = .{ .tv_nsec = 1 } }, null) != 0) return 5;
    var info: p.SigInfo = undefined;
    if (api.sigtimedwait(&mask, &info, &.{ .tv_sec = 1 }) != sig or info.code != p.SI_TIMER or
        info.timerId() != id or info.timerOverrun() != 0 or info.value != cookie) return 6;
    var current: p.ItimerSpec = undefined;
    if (api.timerGettime(id, &current) != 0 or current.value.tv_nsec != 0 or current.value.tv_sec != 0) return 7;
    if (api.timerGetoverrun(id) != 0 or api.timerDelete(id) != 0 or api.timerGettime(id, &current) != p.negErrno(.EINVAL)) return 8;
    if (api.clockNanosleep(p.CLOCK_THREAD_CPUTIME_ID, 0, &.{}, null) != p.negErrno(.EINVAL)) return 9;
    if (api.clockNanosleep(p.CLOCK_PROCESS_CPUTIME_ID, p.TIMER_ABSTIME, &.{}, null) != 0) return 10;
    return 0;
}

/// Check the SDK and both Linux libc runtimes, then run real commands.
pub fn run() void {
    const pid = api.fork();
    assert(pid >= 0, "timers: SDK fork");
    if (pid == 0) api.exitGroup(sdk());
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "timers: SDK status");
    probe("--itimer", "musl interval timers passed\n");
    cater.io.writeAll(1, passed(86) ++ "Interval timers, alarm replacement, periodic delivery and time validation\n");

    probe("--timers", "musl POSIX timers passed\n");
    cater.io.writeAll(1, passed(87) ++ "POSIX timers, queued payloads, overruns, signalfd and absolute deadlines\n");

    probe("--cpu-timers", "musl CPU timers passed\n");
    cater.io.writeAll(1, passed(88) ++ "CPU timers, process and thread clocks, targeted signals and libc callbacks\n");

    probe("--timer-life", "musl timer lifetime passed\n");
    cater.io.writeAll(1, passed(89) ++ "Timer lifetime, signal pressure, fork, exit and exec replacement\n");

    probe("--cpu-sleep", "musl CPU sleeps passed\n");
    cater.io.writeAll(1, passed(90) ++ "CPU sleeps, interruption, relative process and absolute worker deadlines\n");

    const busy = "i=0; while [ $i -lt 1000000 ]; do i=$((i+1)); done";
    support.tool(&.{ "/bin/timeout", "--cpu", "100ms", "busybox", "sleep", "0.25" }, 0, "");
    support.tool(&.{ "/bin/timeout", "--cpu", "-v", "60ms", "busybox", "sh", "-c", busy }, 124, "CPU budget exhausted");
    support.tool(&.{ "/bin/timeout", "--cpu", "-g", "-k", "50ms", "-v", "100ms", "busybox", "sh", "-c", "trap '' TERM; " ++ busy }, 124, "sending signal 9 to group");
    support.tool(&.{ "/bin/timeout", "--cpu", "--preserve-status", "60ms", "busybox", "sh", "-c", busy }, 143, "");
    cater.io.writeAll(1, passed(91) ++ "CPU budgets, blocked commands, group escalation and preserved signal status\n");
}
