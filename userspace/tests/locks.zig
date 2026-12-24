//! Userspace advisory lock acceptance. Each test owns all descriptions,
//! command children and scratch names. Only file contents survive reboot.

const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const neg = p.negErrno;
const support = @import("support.zig");
const assert = support.assert;
const tool = harness.tool;
const passed = support.passed;
const probe = harness.probe;

fn open(path: [*:0]const u8, flags: u32) i32 {
    const result = api.open(path, flags, 0o600);
    assert(result >= 0, "lock: open");
    return @intCast(result);
}

fn close(fd: i32) void {
    assert(api.close(fd) == 0, "lock: close");
}

fn record(fd: i32, command: u32, mode: i16, start: i64, len: i64) i64 {
    var lock = p.Flock{ .l_type = mode, .l_start = start, .l_len = len };
    return api.recordLock(fd, command, &lock);
}

fn vacant(fd: i32, command: u32) bool {
    var lock = p.Flock{ .l_type = p.F_WRLCK };
    return api.recordLock(fd, command, &lock) == 0 and lock.l_type == p.F_UNLCK;
}

const readonly = p.Flock{ .l_type = p.F_WRLCK };

fn records() void {
    const path = "/tmp/lock-ranges";
    const a = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    defer close(a);
    const b = open(path, p.O_RDWR);
    assert(api.unlink(path, 0) == 0, "lock: unlink");
    assert(record(a, p.F_SETLK, p.F_WRLCK, 9, -5) == 0, "lock: range");
    assert(vacant(b, p.F_GETLK), "lock: visible to same owner");
    var lock = p.Flock{ .l_type = p.F_RDLCK };
    assert(api.recordLock(b, p.F_OFD_GETLK, &lock) == 0 and lock.l_type == p.F_WRLCK and
        lock.l_start == 4 and lock.l_len == 5 and lock.l_pid == api.getpid(), "lock: conflict");
    assert(record(b, p.F_OFD_SETLK, p.F_WRLCK, 6, 3) == neg(.EAGAIN), "lock: accepted overlap");
    assert(api.syscall3(p.Sys.fcntl, @intCast(a), p.F_SETLK, 1) == neg(.EFAULT), "lock: unreadable input");
    assert(api.syscall3(p.Sys.fcntl, @intCast(b), p.F_OFD_GETLK, @intFromPtr(&readonly)) == neg(.EFAULT), "lock: read-only query");
    assert(!vacant(a, p.F_OFD_GETLK), "lock: lost grant");
    close(b);
    assert(vacant(a, p.F_OFD_GETLK), "lock: independent close");
}

fn descriptions() void {
    const path = "/tmp/lock-identity";
    const a = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    const b = open(path, p.O_RDWR);
    defer close(b);
    const alias = api.dup(a);
    assert(alias >= 0, "lock: duplicate");
    assert(api.flock(a, p.LOCK_EX) == 0 and record(a, p.F_OFD_SETLK, p.F_WRLCK, 4, 0) == 0, "lock: mixed grants");
    assert(api.unlink(path, 0) == 0, "lock: unlink open");
    const fresh = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    assert(api.flock(fresh, p.LOCK_EX | p.LOCK_NB) == 0 and vacant(fresh, p.F_GETLK), "lock: reused name");
    close(fresh);
    assert(api.unlink(path, 0) == 0, "lock: unlink replacement");
    close(a);
    assert(api.flock(b, p.LOCK_SH | p.LOCK_NB) == neg(.EAGAIN), "lock: alias lifetime");
    assert(!vacant(b, p.F_GETLK) and vacant(@intCast(alias), p.F_OFD_GETLK), "lock: owner identity");
    close(@intCast(alias));
    assert(api.flock(b, p.LOCK_SH | p.LOCK_NB) == 0 and vacant(b, p.F_GETLK), "lock: final release");
    assert(api.flock(b, p.LOCK_UN) == 0, "lock: unlock");
    assert(api.flock(b, 0) == neg(.EINVAL) and api.flock(-1, p.LOCK_SH) == neg(.EBADF), "lock: invalid");
}

fn blockedCommand(path: [*:0]const u8, held: i32) void {
    var st: p.Stat = undefined;
    assert(api.fstat(held, &st) == 0 and api.flock(held, p.LOCK_EX) == 0, "lock: blocker");
    const pid = api.fork();
    assert(pid >= 0, "lock: waiter fork");
    if (pid == 0) {
        if (api.close(held) < 0) api.exitGroup(126);
        const argv = [_:null]?[*:0]const u8{ "flock", "-s", "-F", path, "/bin/busybox", "true" };
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve("/bin/flock", &argv, &envp);
        api.exitGroup(127);
    }
    var id: ?u32 = null;
    var found = false;
    for (0..1000) |_| {
        var buf: [1024]u8 = undefined;
        const data = cater.procfs.readFile(p.AT_FDCWD, "/proc/locks", &buf) catch unreachable;
        var rows: cater.locks.Stream = .{};
        id = null;
        for (data) |c| {
            const row = (rows.feed(c) catch unreachable) orelse continue;
            if (row.ino != st.st_ino or row.kind != .FLOCK) continue;
            if (!row.waiting and row.pid == api.getpid()) id = row.id;
            if (row.waiting and row.pid == pid and row.id == id and row.mode == .READ) found = true;
        }
        rows.finish() catch unreachable;
        if (found) break;
        _ = api.nanosleep(&.{ .tv_nsec = 1_000_000 });
    }
    assert(found, "lock: missing dependency");
    var a: [24]u8 = undefined;
    var b: [24]u8 = undefined;
    const child = std.fmt.bufPrintSentinel(&a, "{d}", .{pid}, 0) catch unreachable;
    const ino = std.fmt.bufPrintSentinel(&b, "{d}", .{st.st_ino}, 0) catch unreachable;
    tool(&.{ "/bin/lslocks", "-n", "-b", "-i", ino.ptr, "-p", child.ptr }, 0, "WAIT FLOCK READ");
    tool(&.{ "/bin/lslocks", "-n", "-b", "-p", "-1" }, 0, "");
    close(held);
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "lock: command wake");
}

fn commands() void {
    const path = "/tmp/lock-cmd";
    tool(&.{ "/bin/flock", "-x", path, "lslocks", "-n" }, 0, "HELD FLOCK WRITE");
    tool(&.{ "/bin/flock", "-s", "-o", path, "-c", "lslocks -n" }, 0, "HELD FLOCK READ");
    tool(&.{ "/bin/flock", "-F", "--start", "9", "--length", "4", path, "lslocks", "-n", "-p", "-1" }, 0, " 9 12\n");
    tool(&.{ "/bin/flock", path, "-c", "exit 17" }, 17, "");
    tool(&.{ "/bin/flock", "-F", "-o", path, "lslocks" }, 2, "usage:");
    tool(&.{ "/bin/lslocks", "-b", "-n" }, 0, "");
    tool(&.{ "/bin/lslocks", "-i", "x" }, 2, "usage:");
    tool(&.{ "/bin/busybox", "flock", "-n", path, "lslocks", "-n" }, 0, "HELD FLOCK WRITE");
    tool(&.{ "/usr/bin/busybox", "flock", "-s", path, "lslocks", "-n" }, 0, "HELD FLOCK READ");
    const held = open(path, p.O_RDWR);
    assert(api.flock(held, p.LOCK_EX) == 0, "lock: command owner");
    tool(&.{ "/bin/flock", "-n", "-E", "42", path, "echo", "unexpected" }, 42, "");
    var before: p.Timespec = undefined;
    var after: p.Timespec = undefined;
    assert(api.clockGettime(p.CLOCK_MONOTONIC, &before) == 0, "lock: start");
    tool(&.{ "/bin/flock", "-w", "12ms", "-E", "43", path, "echo", "unexpected" }, 43, "");
    assert(api.clockGettime(p.CLOCK_MONOTONIC, &after) == 0, "lock: end");
    assert((after.waitMicros() catch unreachable) -| (before.waitMicros() catch unreachable) >= 12000, "lock: short deadline");
    tool(&.{ "/bin/flock", "--fcntl", "-n", path, "lslocks", "-p", "-1" }, 0, "HELD OFDLCK WRITE -1");
    var buf: [24]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&buf, "{d}", .{held}, 0) catch unreachable;
    tool(&.{ "/bin/flock", "-u", name.ptr }, 0, "");
    tool(&.{ "/bin/flock", "-n", path, "echo", "free" }, 0, "free\n");
    blockedCommand(path, held);
    assert(api.unlink(path, 0) == 0, "lock: cleanup");
}

fn persistent(first: bool) void {
    const original = "/data/lock-a.bin";
    const moved = "/data/lock-b.bin";
    if (first) {
        const fd = open(original, p.O_RDWR | p.O_CREAT | p.O_EXCL);
        defer close(fd);
        assert(api.flock(fd, p.LOCK_EX) == 0 and record(fd, p.F_OFD_SETLK, p.F_WRLCK, 0, 0) == 0, "lock: disk");
        assert(api.write(fd, "lock") == 4 and api.rename(original, moved) == 0, "lock: move");
        const peer = open(moved, p.O_RDWR);
        defer close(peer);
        assert(!vacant(peer, p.F_GETLK) and api.flock(peer, p.LOCK_SH | p.LOCK_NB) == neg(.EAGAIN), "lock: moved inode");
        assert(api.lseek(peer, 4, p.SEEK_SET) == 4 and api.write(peer, "ed") == 2, "lock: advisory write");
        assert(api.fsync(peer) == 0, "lock: disk sync");
    } else {
        const fd = open(moved, p.O_RDWR);
        assert(vacant(fd, p.F_GETLK) and api.flock(fd, p.LOCK_EX | p.LOCK_NB) == 0, "lock: stale after reboot");
        var bytes: [6]u8 = undefined;
        assert(api.read(fd, &bytes) == bytes.len and std.mem.eql(u8, &bytes, "locked"), "lock: disk contents");
        close(fd);
        assert(api.unlink(moved, 0) == 0, "lock: disk cleanup");
    }
}

/// Require the same lock and lifetime semantics on both boots.
pub fn run(first: bool) void {
    records();
    cater.io.writeAll(1, passed(229) ++ "Record lock SDK, queries, process aliases and invalid memory\n");
    descriptions();
    cater.io.writeAll(1, passed(230) ++ "Description lock SDK, separate opens, ranges and descriptor lifetime\n");
    commands();
    cater.io.writeAll(1, passed(231) ++ "Lock commands, timeouts, child status, BusyBox and lock reports\n");
    persistent(first);
    cater.io.writeAll(1, passed(232) ++ "Persistent advisory locks, rename, unlink, replacement and reboot\n");
    probe("--locks-ranges", "locks ranges passed\n");
    cater.io.writeAll(1, passed(233) ++ "Linux record ranges, negative lengths, offsets, merging and permissions\n");
    probe("--locks-process", "locks process passed\n");
    cater.io.writeAll(1, passed(234) ++ "Linux process locks, fork ownership, last operation and descriptor replacement\n");
    probe("--locks-descriptions", "locks descriptions passed\n");
    cater.io.writeAll(1, passed(235) ++ "Linux description locks, flock, OFD, local handoff and queued rights\n");
    probe("--locks-wait", "locks wait passed\n");
    cater.io.writeAll(1, passed(236) ++ "Linux lock waits, cross-file deadlocks, close and wakeup\n");
    probe("--locks-signals", "locks signals passed\n");
    cater.io.writeAll(1, passed(237) ++ "Linux lock interruption, signals, restart and blocked descriptor reuse\n");
    probe("--locks-race", "locks race passed\n");
    cater.io.writeAll(1, passed(238) ++ "Concurrent file locking, six independent writers and serialized increments\n");
    probe("--locks-capacity", "locks capacity passed\n");
    cater.io.writeAll(1, passed(239) ++ "Lock table capacity, split rollback, retained snapshots and recovery\n");
    probe("--locks-lifetime", "locks lifetime passed\n");
    cater.io.writeAll(1, passed(240) ++ "Linux lock lifetime, exec, close-on-exec and process exit\n");
    tool(&.{ "/bin/lslocks", "-n" }, 0, "");
}
