//! User integration suites for Linux event descriptors. Each C probe owns
//! its descriptors and waits for all children before returning.

const harness = @import("command.zig");
const cater = @import("cater");
const support = @import("support.zig");
const passed = support.passed;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, option }, null, 0, expected, true);
}

/// Check each Linux interface with statically and dynamically linked musl.
pub fn run() void {
    both("--eventfd", "musl eventfd passed\n");
    cater.io.writeAll(1, passed(57) ++ "Linux eventfd, semaphore reads, overflow, fork and rollback\n");
    both("--timerfd", "musl timerfd passed\n");
    cater.io.writeAll(1, passed(58) ++ "Linux timerfd, absolute and relative schedules, overruns and rearm\n");
    both("--epoll", "musl epoll passed\n");
    cater.io.writeAll(1, passed(59) ++ "Linux epoll, edge and one-shot delivery, fd reuse and fairness\n");
    both("--epoll-wait", "musl epoll wait passed\n");
    cater.io.writeAll(1, passed(60) ++ "Linux epoll waits, nested timers, cross-process wake, signal masks and pthreads\n");
    transfer();
    cater.io.writeAll(1, passed(61) ++ "Event SDK, epoll and counter transfer, timer state and close-on-exec\n");
    commands();
    cater.io.writeAll(1, passed(62) ++ "Event tools, timer overruns, thread round trips and invalid arguments\n");
    both("--pselect", "musl pselect passed\n");
    cater.io.writeAll(1, passed(63) ++ "Linux pselect, select, fd bitsets, masks, hangup, errors and timer waits\n");
    both("--signalfd", "musl signalfd passed\n");
    cater.io.writeAll(1, passed(64) ++ "Linux signalfd, blocked masks, records, queue limits, readv and rollback\n");
    both("--signalfd-life", "musl signal lifetime passed\n");
    cater.io.writeAll(1, passed(65) ++ "Signal descriptor lifetime, fork, exec, child status and reconfiguration\n");
    both("--signalfd-threads", "musl signal threads passed\n");
    cater.io.writeAll(1, passed(66) ++ "Signal descriptor threads, targeted delivery and four competing readers\n");
    signalSdk();
    cater.io.writeAll(1, passed(67) ++ "Signal SDK, socket transfer, process and thread payloads and pselect\n");
    timedCommands();
    cater.io.writeAll(1, passed(68) ++ "Timed commands, deadlines, escalation, exit codes, environment and pipelines\n");
    both("--timeout", "musl timeout passed\n");
    cater.io.writeAll(1, passed(69) ++ "Signal forwarding, blocked masks and ignored child dispositions\n");
}

const assert = support.assert;
const p = cater.abi.posix;
const api = cater.posix;
const events = cater.events;
const local = cater.local;

fn transfer() void {
    var pair: [2]i32 = undefined;
    assert(local.pair(p.SOCK_SEQPACKET | p.SOCK_CLOEXEC, &pair) == 0, "suite61: socketpair");
    defer _ = api.close(pair[0]);
    defer _ = api.close(pair[1]);
    const set: i32 = @intCast(api.epollCreate1(p.O_CLOEXEC));
    const counter: i32 = @intCast(api.eventfd(5, p.O_CLOEXEC | p.O_NONBLOCK));
    const timer: i32 = @intCast(api.timerfdCreate(p.CLOCK_BOOTTIME, p.O_CLOEXEC));
    assert(set >= 0 and counter >= 0 and timer >= 0, "suite61: open");
    const tag = 0x1234_5678_abcd_ef00;
    assert(api.epollCtl(set, p.EPOLL_CTL_ADD, counter, &.{ .events = p.POLLIN | p.EPOLLONESHOT, .data = tag }) == 0, "suite61: register counter");
    assert(api.epollCtl(set, p.EPOLL_CTL_ADD, timer, &.{ .events = p.POLLIN, .data = tag + 1 }) == 0, "suite61: register timer");
    // Passing a set down a socket it watches cannot keep that socket alive.
    assert(api.epollCtl(set, p.EPOLL_CTL_ADD, pair[1], &.{ .events = p.POLLIN }) == 0, "suite61: register socket");
    assert(local.send(pair[0], "x", &.{ set, counter, timer }, 0) == 1, "suite61: queue rights");
    assert(api.close(set) == 0 and api.close(timer) == 0 and api.close(counter) == 0, "suite61: close send copies");

    var received: local.Received = .{};
    defer received.close();
    var byte: [1]u8 = undefined;
    assert(local.receive(pair[1], &byte, &received, p.MSG_CMSG_CLOEXEC) == 1 and received.count == 3, "suite61: receive");
    for (received.descriptors[0..received.count]) |fd| assert(api.fcntl(fd, p.F_GETFD, 0) == p.FD_CLOEXEC, "suite61: cloexec");
    const group = received.descriptors[0];
    const source = received.descriptors[1];
    const clock = received.descriptors[2];
    const timeout = p.Timespec{ .tv_sec = 2 };
    var output: [3]p.EpollEvent = undefined;
    assert(api.epollPwait2(group, &output, &timeout, &@as(u64, 0)) == 1 and output[0].data == tag, "suite61: preserved counter watch");
    assert(events.signal(source, 2) == 0 and api.epollWait(group, &output, 0) == 0, "suite61: disabled watch");
    var value: u64 = undefined;
    assert(events.read(source, &value) == 0 and value == 7, "suite61: counter value");
    var old: p.ItimerSpec = undefined;
    const spec = p.ItimerSpec{ .value = .{ .tv_nsec = 1_000_000 }, .interval = .{ .tv_sec = 1 } };
    assert(api.timerfdSettime(clock, 0, &spec, &old) == 0 and old.value.tv_sec == 0 and old.value.tv_nsec == 0, "suite61: arm");
    assert(api.timerfdGettime(clock, &old) == 0 and old.interval.tv_sec == 1, "suite61: interval");
    assert(api.epollPwait(group, &output, 2000, null) == 1 and output[0].data == tag + 1, "suite61: preserved timer watch");
    assert(events.read(clock, &value) == 0 and value > 0, "suite61: expiration");
}

fn commands() void {
    harness.tool(&.{ "/bin/events", "4", "3" }, 0, "events: samples=4 period_ms=3 missed=");
    harness.tool(&.{ "/bin/events", "1", "0" }, 2, "usage: events");
    harness.tool(&.{ "/bin/events", "1001" }, 2, "usage: events");
    harness.tool(&.{ "/bin/events", "bad" }, 2, "usage: events");
}

fn signalSdk() void {
    // PID 1 rejects default-fatal signals. Keep that protection under test
    // and exercise ordinary process delivery in an independent receiver.
    assert(api.queueSignal(1, null, p.SIGUSR1, 45) == p.negErrno(.EPERM), "suite67: init protection");
    const receiver = api.fork();
    assert(receiver >= 0, "suite67: receiver fork");
    if (receiver == 0) {
        receiveSignalFile();
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(receiver), &status, 0) == receiver and status == 0, "suite67: receiver");
}

fn receiveSignalFile() void {
    var pair: [2]i32 = undefined;
    assert(local.pair(p.SOCK_SEQPACKET | p.SOCK_CLOEXEC, &pair) == 0, "suite67: pair");
    defer _ = api.close(pair[0]);
    defer _ = api.close(pair[1]);
    const mask = p.signalBit(p.SIGUSR1) | p.signalBit(p.SIGUSR2);
    var old: u64 = undefined;
    assert(api.sigprocmask(p.SIG_BLOCK, &mask, &old) == 0, "suite67: block");
    defer assert(api.sigprocmask(p.SIG_SETMASK, &old, null) == 0, "suite67: restore");
    const pid = api.fork();
    assert(pid >= 0, "suite67: fork");
    if (pid == 0) {
        const fd: i32 = @intCast(api.signalfd(-1, &mask, p.O_CLOEXEC | p.O_NONBLOCK));
        if (fd < 0 or local.send(pair[0], "s", &.{fd}, 0) != 1) api.exitGroup(1);
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite67: sender");
    var byte: [1]u8 = undefined;
    var rights: local.Received = .{};
    defer rights.close();
    assert(local.receive(pair[1], &byte, &rights, p.MSG_CMSG_CLOEXEC) == 1 and rights.count == 1, "suite67: transfer");
    const fd = rights.descriptors[0];
    const group: u32 = @intCast(api.getpid());
    var records: [3]p.SignalFdInfo = undefined;
    assert(events.readSignals(fd, &records) == p.negErrno(.EAGAIN), "suite67: initially empty");
    assert(api.queueSignal(group, null, p.SIGUSR1, 45) == 0, "suite67: process value");
    assert(api.queueSignal(group, @intCast(api.gettid()), p.SIGUSR2, 0x600000004) == 0, "suite67: thread value");
    var set: p.FdSet = .{};
    set.insert(@intCast(fd));
    const timeout = p.Timespec{ .tv_sec = 1 };
    assert(api.pselect(@intCast(fd + 1), &set, null, null, &timeout, &mask) == 1 and set.contains(@intCast(fd)), "suite67: pselect");
    assert(events.readSignals(fd, &records) == 2, "suite67: two records");
    assert(records[0].signo == p.SIGUSR2 and records[0].pid == group and records[0].ptr == 0x600000004, "suite67: caller queue first");
    assert(records[1].signo == p.SIGUSR1 and records[1].code == -1 and records[1].int == 45, "suite67: process queue second");
    var pending: u64 = 0;
    assert(api.sigpending(&pending) == 0 and pending & mask == 0, "suite67: drained");
}

fn timedCommands() void {
    const timeout = "/bin/timeout";
    harness.captureTool(&.{ timeout, "0", "echo", "ok" }, null, 0, "ok\n", true);
    harness.captureTool(&.{ timeout, "1.5s", "cat" }, "stream input\n", 0, "stream input\n", true);
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path| {
        harness.captureTool(&.{ timeout, "5s", path, "sh", "-c", "exit 23" }, null, 23, "", true);
        harness.captureTool(&.{ path, "sh", "-c", "export PATH=/missing:/bin CHECK=passed; /bin/timeout 5s busybox sh -c 'echo $CHECK'" }, null, 0, "passed\n", true);
    }
    harness.tool(&.{ timeout, "-v", "30ms", "busybox", "sleep", "2" }, 124, "sending signal 15");
    harness.tool(&.{ timeout, "-v", "-s", "19", "-k", "20ms", "30ms", "busybox", "sleep", "2" }, 124, "sending signal 9");
    harness.tool(&.{ "/bin/busybox", "sh", "-c", "trap \"\" TERM; exec timeout -v -k 20ms 40ms busybox sleep 3" }, 124, "sending signal 9");
    harness.tool(&.{ timeout, "--preserve-status", "-s", "KILL", "30ms", "busybox", "sleep", "2" }, 137, "");
    harness.tool(&.{ timeout, "-s", "0", "2s", "echo" }, 125, "usage: timeout");
    harness.tool(&.{ timeout, "1s", "/etc/motd" }, 126, "cannot run");
    harness.tool(&.{ timeout, "1s", "no-such-command" }, 127, "cannot run");
}
