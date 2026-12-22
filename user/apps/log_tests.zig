//! Userspace system logging acceptance. Each service owns a distinct
//! file or socket and exits before its name is reused. Synchronize on
//! actual output or a bounded deadline, never on a guessed start delay.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const logs = cater.logs;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const capture = support.captureTool;
const probe = @import("network_support.zig").probe;
const Child = @import("command_child.zig").Child;
const busyboxes = [_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" };

fn remove(path: [*:0]const u8) void {
    assert(api.unlink(path, 0) == 0, "log: remove");
}

fn absent(path: [*:0]const u8) void {
    var st: p.Stat = .{};
    assert(api.stat(path, &st) == p.negErrno(.ENOENT), "log: stale name");
}

fn contents(path: [*:0]const u8, storage: []u8) []const u8 {
    return cater.procfs.readFile(p.AT_FDCWD, path, storage) catch {
        assert(false, "log: file contents");
        unreachable;
    };
}

fn contains(bytes: []const u8, needle: []const u8) bool {
    return mem.indexOf(u8, bytes, needle) != null;
}

fn awaitFile(path: [*:0]const u8, expected: []const u8) void {
    var buf: [4096]u8 = undefined;
    for (0..1500) |_| {
        if (cater.procfs.readFile(p.AT_FDCWD, path, &buf)) |bytes| {
            if (contains(bytes, expected)) return;
        } else |_| {}
        _ = api.nanosleep(&.{ .tv_nsec = std.time.ns_per_ms });
    }
    cater.io.eprint("log: missing {s} in {s}\n", .{ expected, mem.span(path) });
    assert(false, "log: file deadline");
}

fn clear() void {
    assert(api.klogctl(.clear, null, 0) == 0, "log: clear");
}

fn sdk() void {
    clear();
    var read = logs.Reader.init(.end) catch unreachable;
    defer read.deinit();
    var send = logs.Sender.init(null) catch unreachable;
    defer send.deinit();
    assert((read.next(std.time.ns_per_ms) catch unreachable) == null, "log: reader deadline");
    send.send(5, "sdk", "part\n\\\x1b") catch unreachable;
    const one = (read.next(0) catch unreachable).?;
    assert(one.facility() == 1 and one.level() == 5 and mem.eql(u8, one.text, "sdk: part\\x0a\\x5c\\x1b"), "log: record");
    var independent = logs.Reader.init(.cleared) catch unreachable;
    defer independent.deinit();
    assert((independent.next(0) catch unreachable).?.sequence == one.sequence, "log: replay cursor");
    clear();
    var empty = logs.Reader.init(.cleared) catch unreachable;
    defer empty.deinit();
    assert((empty.next(0) catch unreachable) == null, "log: clear boundary");
    send.send(150, "sdk", "second") catch unreachable;
    const next = (read.next(0) catch unreachable).?;
    assert(next.sequence == one.sequence + 1 and next.micros >= one.micros and next.priority == 150, "log: progression");
}

fn replay() void {
    tool(&.{ "/bin/dmesg", "--stats" }, 0, "capacity=262144 unread=");
    tool(&.{ "/bin/dmesg", "-C" }, 0, "");
    tool(&.{ "/bin/logger", "-k", "-p", "daemon.err", "-t", "demo", "ready" }, 0, "");
    tool(&.{ "/bin/logger", "-k", "-p", "local1.debug", "trace" }, 0, "");
    capture(&.{ "/bin/dmesg", "-u", "-t", "-l", "warn+", "-f", "daemon,user" }, null, 0, "daemon.err demo: ready\n", true);
    capture(&.{ "/bin/dmesg", "-r", "-t", "-f", "local1" }, null, 0, "<143>logger: trace\n", true);
    tool(&.{ "/bin/dmesg", "-k" }, 0, "");
    tool(&.{ "/bin/dmesg", "-W", "--timeout", "1ms" }, 124, "");
    tool(&.{ "/bin/dmesg", "-l", "bad" }, 2, "usage:");
    tool(&.{ "/bin/dmesg", "-n", "9" }, 2, "usage:");
    const child = Child.start(&.{ "/bin/dmesg", "-w", "-t", "-l", "err", "--count", "2", "--timeout", "3s" });
    child.output("daemon.err demo: ready\n");
    tool(&.{ "/bin/logger", "-k", "-p", "user.err", "follow" }, 0, "");
    child.output("user.err logger: follow\n");
    child.finish(false);
    for (busyboxes) |path| tool(&.{ path, "dmesg" }, 0, "logger: follow");
    tool(&.{ "/bin/dmesg", "-c" }, 0, "logger: trace");
    tool(&.{"/bin/dmesg"}, 0, "");
}

fn sender() void {
    absent("/dev/log");
    tool(&.{ "/bin/logger", "missing" }, 1, "NoReceiver");
    tool(&.{ "/bin/logger", "-p", "unknown", "bad" }, 2, "usage:");
    tool(&.{ "/bin/logger", "-k", "-u", "/tmp/no", "bad" }, 2, "usage:");
    clear();
    capture(&.{ "/bin/logger", "-k", "-s", "-t", "stdin" }, "first\r\nlast", 0, "stdin: first\nstdin: last\n", true);
    capture(&.{ "/bin/dmesg", "-u", "-t" }, null, 0, "user.notice stdin: first\nuser.notice stdin: last\n", true);
    const large: [990]u8 = @splat('x');
    capture(&.{ "/bin/logger", "-k" }, &large, 1, "MessageTooLong", false);
    clear();
    const receiver = Child.start(&.{ "/bin/syslogd", "-v", "-K", "-l", "warn", "--count", "2", "--timeout", "3s" });
    receiver.output("listening /dev/log\n");
    tool(&.{ "/bin/logger", "filtered" }, 0, "");
    tool(&.{ "/bin/logger", "-p", "auth.err", "-t", "forward", "one", "two" }, 0, "");
    receiver.finish(false);
    var reader = logs.Reader.init(.cleared) catch unreachable;
    defer reader.deinit();
    const m = (reader.next(0) catch unreachable).?;
    assert(m.priority == 35 and contains(m.text, "pid=") and contains(m.text, "forward: one two"), "log: forward");
    assert((reader.next(0) catch unreachable) == null, "log: filter");
    absent("/dev/log");
}

fn service() void {
    const out = "/tmp/log-active";
    const saved = "/tmp/log-saved";
    tool(&.{ "/bin/syslogd", "-O", "/tmp", "--count", "1" }, 1, "OpenFailed");
    absent("/dev/log");
    tool(&.{ "/bin/syslogd", "--timeout", "1ms", "-O", "-" }, 124, "");
    absent("/dev/log");
    const child = Child.start(&.{ "/bin/syslogd", "-v", "-O", out, "--timeout", "6s" });
    child.output("listening /dev/log\n");
    tool(&.{ "/bin/syslogd", "--count", "1", "--timeout", "1ms" }, 1, "BindFailed");
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "log: pipe");
    const fd = cater.local.socket(p.SOCK_DGRAM | p.SOCK_CLOEXEC);
    assert(fd >= 0, "log: sender");
    const name = cater.local.Address.pathname("/dev/log") catch unreachable;
    const injected = "<3>untrusted\n\x1b\\\x00payload\r\n";
    assert(cater.local.sendTo(@intCast(fd), injected, &.{pipe[1]}, 0, &name) == injected.len, "log: send rights");
    assert(api.close(@intCast(fd)) == 0 and api.close(pipe[1]) == 0, "log: drop sender");
    var fds = [_]p.PollFd{.{ .fd = pipe[0], .events = p.POLLIN }};
    assert(api.poll(&fds, 3000) == 1 and fds[0].revents & p.POLLHUP != 0, "log: receiver closed rights");
    assert(api.close(pipe[0]) == 0, "log: pipe release");
    var storage: [4096]u8 = undefined;
    const first = contents(out, &storage);
    var prefix: [64]u8 = undefined;
    const verified = std.fmt.bufPrint(&prefix, "user.err pid={d} uid=0 gid=0 ", .{api.getpid()}) catch unreachable;
    assert(contains(first, verified) and mem.endsWith(u8, first, "untrusted\\x0a\\x1b\\x5c\\x00payload\n") and mem.countScalar(u8, first, '\n') == 1, "log: credentials and framing");
    assert(api.rename(out, saved) == 0, "log: external rotation");
    assert(api.kill(@intCast(child.pid), p.SIGHUP) == 0, "log: reopen");
    awaitFile(out, "");
    tool(&.{ "/bin/logger", "after-reopen" }, 0, "");
    awaitFile(out, "after-reopen");
    assert(api.kill(@intCast(child.pid), p.SIGTERM) == 0, "log: terminate");
    child.finish(false);
    assert(!contains(contents(saved, &storage), "after-reopen"), "log: retired destination");
    remove(out);
    remove(saved);
    absent("/dev/log");
    const old = Child.start(&.{ "/bin/syslogd", "-v", "-u", "/tmp/rebind", "-O", "-", "--timeout", "6s" });
    old.output("listening /tmp/rebind\n");
    remove("/tmp/rebind");
    const current = Child.start(&.{ "/bin/syslogd", "-v", "-u", "/tmp/rebind", "-O", out, "--count", "1", "--timeout", "6s" });
    current.output("listening /tmp/rebind\n");
    assert(api.kill(@intCast(old.pid), p.SIGINT) == 0, "log: interrupt");
    old.finish(false);
    tool(&.{ "/bin/logger", "-u", "/tmp/rebind", "replacement" }, 0, "");
    current.finish(false);
    assert(contains(contents(out, &storage), "logger: replacement"), "log: bound identity");
    remove(out);
    absent("/tmp/rebind");
}

fn busybox() void {
    const out = "/tmp/log-busy";
    const child = Child.start(&.{ "/bin/syslogd", "-v", "-O", out, "--count", "2", "--timeout", "5s" });
    child.output("listening /dev/log\n");
    for (busyboxes) |path| tool(&.{ path, "logger", "-p", "mail.warn", "-t", "busy", "cross" }, 0, "");
    child.finish(false);
    var storage: [1024]u8 = undefined;
    const both = contents(out, &storage);
    assert(mem.count(u8, both, "mail.warning") == 2 and mem.count(u8, both, "busy: cross") == 2, "log: busybox clients");
    remove(out);
    for (busyboxes) |path| {
        // The pinned applets require explicit local delivery of client messages.
        const busy = Child.start(&.{ path, "syslogd", "-n", "-L", "-O", out });
        awaitFile(out, "syslogd started");
        tool(&.{ "/bin/logger", "-p", "user.info", "-t", "native", "interoperation" }, 0, "");
        awaitFile(out, "native: interoperation");
        busy.finish(true);
        remove(out);
        remove("/dev/log");
    }
}

fn rotate() void {
    const out = "/tmp/log-truncate";
    const child = Child.start(&.{ "/bin/syslogd", "-v", "-O", out, "-s", "1", "-b", "0", "--count", "2", "--timeout", "5s" });
    child.output("listening /dev/log\n");
    var send = logs.Sender.init("/dev/log") catch unreachable;
    defer send.deinit();
    const pad: [700]u8 = @splat('a');
    send.send(13, "before", &pad) catch unreachable;
    send.send(13, "after", &pad) catch unreachable;
    child.finish(false);
    var buf: [1024]u8 = undefined;
    const line = contents(out, &buf);
    assert(!contains(line, "before:") and contains(line, "after:"), "log: truncate in place");
    absent(out ++ ".0");
    remove(out);
}

fn disk(first: bool) void {
    const path = "/data/system.log";
    if (first) {
        const child = Child.start(&.{ "/bin/syslogd", "-v", "-O", path, "-s", "1", "-b", "2", "--count", "4", "--timeout", "6s" });
        child.output("listening /dev/log\n");
        var send = logs.Sender.init("/dev/log") catch unreachable;
        defer send.deinit();
        const pad: [700]u8 = @splat('z');
        for ([_][]const u8{ "oldest", "second", "third", "fourth" }) |tag| send.send(30, tag, &pad) catch unreachable;
        child.finish(false);
    }
    var buf: [1024]u8 = undefined;
    for ([_][*:0]const u8{ path, path ++ ".0", path ++ ".1" }, [_][]const u8{ "fourth: ", "third: ", "second: " }) |file, marker| {
        const line = contents(file, &buf);
        assert(contains(line, "daemon.info") and contains(line, marker) and mem.countScalar(u8, line, 'z') == 700 and mem.countScalar(u8, line, '\n') == 1, "log: persistent rotation");
        if (!first) remove(file);
    }
    absent(path ++ ".2");
}

/// Verify commands, services and Linux interfaces on both disk boots.
pub fn run(first: bool) void {
    sdk();
    cater.io.writeAll(1, passed(257) ++ "Kernel log SDK, private cursors, escaped messages and idle deadlines\n");
    replay();
    cater.io.writeAll(1, passed(258) ++ "Log replay commands, filtering, clear marks, follow, counts and both BusyBox readers\n");
    sender();
    cater.io.writeAll(1, passed(259) ++ "Log sender commands, stdin lines, failure codes and kernel forwarding\n");
    service();
    cater.io.writeAll(1, passed(260) ++ "Foreground log receiver, sender credentials, rights disposal, reopen, interrupt and rebinding\n");
    busybox();
    cater.io.writeAll(1, passed(261) ++ "BusyBox system logging, static and dynamic log senders and receivers\n");
    rotate();
    disk(first);
    cater.io.writeAll(1, passed(262) ++ "Persistent log rotation, in-place truncation and retained FAT32 archives across boot\n");
    probe("--log-api", "log api passed\n");
    cater.io.writeAll(1, passed(263) ++ "Linux log actions, control, status, seek errors and priority validation\n");
    probe("--log-cursors", "log cursors passed\n");
    cater.io.writeAll(1, passed(264) ++ "Independent log readers, dup, reopen, fork and socket transfer\n");
    probe("--log-shared", "log shared passed\n");
    cater.io.writeAll(1, passed(265) ++ "Shared kernel log, partial reads across procfs and klogctl\n");
    probe("--log-snapshot", "log snapshot passed\n");
    cater.io.writeAll(1, passed(266) ++ "Log snapshot boundaries, short buffers, newest records and read-clear\n");
    probe("--log-faults", "log faults passed\n");
    cater.io.writeAll(1, passed(267) ++ "Log copy faults, readv, writev, copy rollback and maximum size\n");
    probe("--log-overrun", "log overrun passed\n");
    cater.io.writeAll(1, passed(268) ++ "Kernel log overrun, shared offsets, retained window, priority poll and recovery\n");
    probe("--log-wait", "log wait passed\n");
    cater.io.writeAll(1, passed(269) ++ "Log wait and restart, epoll, signals and three blocking interfaces\n");
    probe("--log-race", "log race passed\n");
    cater.io.writeAll(1, passed(270) ++ "Concurrent system logging, four producers, three consumers and independent audit\n");
    probe("--log-local", "log local passed\n");
    cater.io.writeAll(1, passed(271) ++ "Local log endpoints, pathname replacement, stale sockets and device protection\n");
    probe("--log-libc", "log libc passed\n");
    cater.io.writeAll(1, passed(272) ++ "Musl syslog, facilities, masks, PID and priority override\n");
}
