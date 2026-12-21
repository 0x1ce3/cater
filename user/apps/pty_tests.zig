//! Userspace PTY acceptance. Each test owns its descriptors and any new
//! session. A retained master is closed only after draining its output.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const native = cater.native;
const abi = cater.abi.native;
const pty = cater.pty;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

fn sample() abi.TerminalInfo {
    var rows: [abi.terminal_capacity]abi.TerminalInfo = undefined;
    assert(native.terminals(&rows) == 2, "pty: one live pair");
    assert(rows[0].index == -1 and rows[1].index == 0, "pty: ordered snapshot");
    return rows[1];
}

fn empty() void {
    var rows: [2]abi.TerminalInfo = undefined;
    assert(native.terminals(&rows) == 1 and rows[0].index == -1, "pty: endpoints released");
}

fn inspect() void {
    empty();
    var none: [0]abi.TerminalInfo = .{};
    assert(native.terminals(&none) == 0, "pty: empty snapshot");
    assert(api.syscall2(abi.Sys.terminals, 1, 1) == p.negErrno(.EFAULT), "pty: bad snapshot pointer");
    var pair: pty.Pair = .{};
    assert(pty.open(&pair, &.{ .line = 1 }, null) == p.negErrno(.EINVAL), "pty: reject bad discipline");
    assert(pair.master == -1 and pair.slave == -1, "pty: open rollback");
    empty();
    const size = p.Winsize{ .rows = 31, .cols = 90 };
    assert(pty.open(&pair, null, &size) == 0, "pty: SDK pair");
    defer pair.close();
    var name: [32]u8 = undefined;
    assert(pty.name(pair.master, name[0..2]) == p.negErrno(.ERANGE), "pty: short path");
    assert(pty.name(pair.master, &name) == 10 and std.mem.eql(u8, name[0..11], "/dev/pts/0\x00"), "pty: path");
    assert(api.fcntl(pair.slave, p.F_GETFD, 0) == p.FD_CLOEXEC and api.fcntl(pair.master, p.F_GETFD, 0) == p.FD_CLOEXEC, "pty: close on exec");
    assert(pty.setLocked(pair.master, true) == 0, "pty: lock");
    var row = sample();
    assert(row.locked == 1 and row.slave_opens == 1 and row.rows == 31 and row.cols == 90, "pty: initial metadata");
    assert(pty.setLocked(pair.master, false) == 0, "pty: unlock");
    assert(pty.resize(pair.slave, &.{ .rows = 44, .cols = 101 }) == 0, "pty: resize");
    assert(api.write(pair.master, "ok\n") == 3, "pty: input");
    row = sample();
    assert(row.rows == 44 and row.cols == 101 and row.input_bytes == 3 and row.output_bytes == 4, "pty: both queues");
    assert(row.locked == 0 and row.echo == 1 and row.canonical == 1 and row.session == 0, "pty: detached modes");

    var sockets: [2]i32 = undefined;
    assert(cater.local.pair(p.SOCK_DGRAM, &sockets) == 0, "pty: local endpoints");
    defer for (sockets) |fd| {
        _ = api.close(fd);
    };
    assert(cater.local.send(sockets[0], "f", &.{pair.master}, 0) == 1, "pty: transfer master");
    assert(api.close(pair.master) == 0, "pty: close original");
    pair.master = -1;
    assert(sample().hung_up == 0, "pty: master retained in transit");
    var received: cater.local.Received = .{};
    var buf: [16]u8 = undefined;
    assert(cater.local.receive(sockets[1], &buf, &received, p.MSG_CMSG_CLOEXEC) == 1 and received.count == 1, "pty: receive master");
    const fd = received.descriptors[0];
    assert(api.read(fd, &buf) == 4 and std.mem.eql(u8, buf[0..4], "ok\r\n"), "pty: retained echo");
    assert(api.read(pair.slave, &buf) == 3 and std.mem.eql(u8, buf[0..3], "ok\n"), "pty: retained input");
    received.close();
    assert(sample().hung_up == 1, "pty: final master close");
    assert(api.read(pair.slave, &buf) == 0, "pty: hangup EOF");
}

fn collect(pid: i64) void {
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "pty: child result");
}

fn launch() void {
    const outer = api.fork();
    assert(outer >= 0, "pty: isolated process");
    if (outer != 0) {
        collect(outer);
        return;
    }
    _ = api.alarm(15);
    // Leave 0, 1 and 2 free to exercise descriptor collisions during login.
    for (0..3) |fd| _ = api.close(@intCast(fd));
    var master: i32 = -1;
    const pid = pty.fork(&master, null, &.{ .rows = 34, .cols = 92 });
    if (pid == 0) {
        if (api.tcgetpgrp(0) != api.getpid() or api.tcgetsid(2) != api.getpid()) api.exitGroup(1);
        var size: p.Winsize = undefined;
        if (api.windowSize(1, &size) != 0 or size.rows != 34 or size.cols != 92) api.exitGroup(2);
        const argv = [_:null]?[*:0]const u8{"tty"};
        const env = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve("/bin/tty", &argv, &env);
        api.exitGroup(127);
    }
    if (pid < 0 or master != 0) api.exitGroup(3);
    const expected = "/dev/pts/0\r\n";
    var output: [expected.len]u8 = undefined;
    var used: usize = 0;
    while (used < output.len) {
        const n = api.read(master, output[used..]);
        if (n <= 0) api.exitGroup(4);
        used += @intCast(n);
    }
    if (!std.mem.eql(u8, &output, expected)) api.exitGroup(5);
    collect(pid);
    _ = api.close(master);
    api.exitGroup(0);
}

fn commands() void {
    tool(&.{ "/bin/tty", "-v" }, 0, "rows 24 columns 80");
    tool(&.{ "/bin/tty", "-a" }, 0, "/dev/console");
    tool(&.{ "/bin/tty", "-x" }, 2, "usage: tty");
    support.captureTool(&.{ "/bin/tty", "-s" }, "", 1, "", true);
    support.captureTool(&.{"/bin/tty"}, "", 1, "not a tty\n", true);
    support.captureTool(&.{ "/bin/sh", "-c", "echo \"$0/$1\"; exit 17", "cat", "clock" }, null, 17, "cat/clock\n", true);
    tool(&.{ "/bin/sh", "-c" }, 2, "requires a command");
    const path = "/tmp/pty-record";
    support.captureTool(&.{ "/bin/busybox", "script", "-q", "-c", "tty", path }, null, 0, "/dev/pts/0\r\n", true);
    support.captureTool(&.{ "/bin/cat", path }, null, 0, "/dev/pts/0\r\n", true);
    assert(api.unlink(path, 0) == 0, "pty: remove transcript");
}

/// Test independent terminals, Linux session control and real command output.
pub fn run() void {
    inspect();
    empty();
    cater.io.writeAll(1, passed(117) ++ "PTY SDK, snapshots, rollback, descriptor transfer and final close\n");
    launch();
    empty();
    cater.io.writeAll(1, passed(118) ++ "PTY launch, controlling session, descriptor collisions and exec\n");
    probe("--pty", "musl pseudoterminal paths and lifetime passed\n");
    cater.io.writeAll(1, passed(119) ++ "Linux PTY paths, open locks, copies, editing and hangup\n");
    probe("--pty-control", "musl controlling terminal isolation passed\n");
    probe("--pty-session", "musl forkpty sessions and hangup passed\n");
    cater.io.writeAll(1, passed(120) ++ "PTY sessions, controlling aliases, forkpty, resize and hangup signals\n");
    probe("--pty-jobs", "musl pseudoterminal job control passed\n");
    cater.io.writeAll(1, passed(121) ++ "PTY jobs, background stops, foreground handoff and interrupts\n");
    probe("--pty-packets", "musl terminal packets and flow control passed\n");
    cater.io.writeAll(1, passed(122) ++ "PTY packets, software flow control, queue flushes, select and epoll\n");
    probe("--pty-pressure", "musl full duplex terminal pressure passed\n");
    probe("--pty-wait", "musl terminal interruption and blocked hangup passed\n");
    cater.io.writeAll(1, passed(123) ++ "PTY backpressure, concurrent transfers, interrupted waits and close\n");
    probe("--pty-pool", "musl terminal allocation and reuse passed\n");
    empty();
    cater.io.writeAll(1, passed(124) ++ "PTY allocation, directory walks, exhaustion and concurrent reuse\n");
    commands();
    empty();
    cater.io.writeAll(1, passed(125) ++ "Terminal commands, tty inventory, shell scripts and BusyBox recording\n");
}
