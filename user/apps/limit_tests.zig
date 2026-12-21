//! Userspace resource integration. Limits are changed only in disposable
//! children. Every descriptor and child is collected before the next test.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;

fn probe(arg: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, arg }, null, 0, expected, true);
}

fn sdk() u8 {
    var old: p.Rlimit = undefined;
    if (api.getrlimit(p.RLIMIT_NOFILE, &old) != 0 or old.rlim_cur != 64) return 1;
    if (api.prlimit(0, p.RLIMIT_NOFILE, &.{ .rlim_cur = 8, .rlim_max = 9 }, &old) != 0 or old.rlim_max != 64) return 2;
    if (api.setrlimit(p.RLIMIT_NOFILE, &old) != p.negErrno(.EPERM)) return 3;
    const mask = p.signalBit(p.SIGXFSZ);
    if (api.sigprocmask(p.SIG_BLOCK, &mask, null) != 0 or api.setrlimit(p.RLIMIT_FSIZE, &.{ .rlim_cur = 6 }) != 0) return 4;
    const name = "/tmp/limit-sdk";
    const file = api.openat(p.AT_FDCWD, name, p.O_RDWR | p.O_CREAT | p.O_TRUNC, 0o600);
    if (file < 0 or api.unlinkat(p.AT_FDCWD, name, 0) != 0) return 5;
    const fd: i32 = @intCast(file);
    defer _ = api.close(fd);
    const parts = [_]p.IoVec{ .input("abc"), .input("de") };
    if (api.pwritev(fd, &parts, 0) != 5 or api.pwritev2(fd, &parts, 0, p.RWF_APPEND) != 1) return 6;
    if (api.lseek(fd, 0, p.SEEK_CUR) != 0 or api.pwrite(fd, "!", 5) != 1) return 7;
    var buf: [6]u8 = undefined;
    const dest = [_]p.IoVec{ .output(buf[0..2]), .output(buf[2..]) };
    if (api.preadv(fd, &dest, 0) != 6 or !std.mem.eql(u8, &buf, "abcde!")) return 8;
    if (api.preadv2(fd, &dest, -1, 0) != 6 or api.lseek(fd, 0, p.SEEK_CUR) != 6) return 9;
    if (api.write(fd, "?") != p.negErrno(.EFBIG)) return 10;
    if (api.sigtimedwait(&mask, null, &.{}) != p.SIGXFSZ) return 11;
    return 0;
}

/// Check unit conversions, kernel enforcement and both libc environments.
pub fn run() void {
    const child = api.fork();
    assert(child >= 0, "limits: fork");
    if (child == 0) api.exitGroup(sdk());
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "limits: SDK");
    probe("--limits", "musl resource limits passed\n");
    cater.io.writeAll(1, passed(92) ++ "Resource limits, SDK exchange, thread sharing, parent updates and exec\n");
    probe("--fd-limits", "musl descriptor limits passed\n");
    cater.io.writeAll(1, passed(93) ++ "Descriptor limits, retained high numbers, concurrent allocation and pair rollback\n");
    probe("--file-limits", "musl file limits passed\n");
    cater.io.writeAll(1, passed(94) ++ "File size limits, partial writes, RAM and disk append, sendfile and shrink\n");
    probe("--vector-files", "musl vector files passed\n");
    cater.io.writeAll(1, passed(95) ++ "Positional vectors, shared cursors, append overrides and fault prefixes\n");
    probe("--task-limits", "musl task limits passed\n");
    cater.io.writeAll(1, passed(96) ++ "Task limits, fork and clone refusal, queued signals and timer reservations\n");
    probe("--cpu-limits", "musl CPU limits passed\n");
    cater.io.writeAll(1, passed(97) ++ "CPU limits, parallel consumption, soft notification and hard termination\n");
    support.captureTool(&.{ "/bin/prlimit", "-p", "1", "--nofile" }, null, 0, "nofile 64 64\n", true);
    support.captureTool(&.{ "/bin/prlimit", "--nofile=9:20", "--fsize=512:", "--", "prlimit", "--nofile", "--fsize" }, null, 0, "fsize 512 unlimited\nnofile 9 20\n", true);
    support.tool(&.{ "/bin/prlimit", "--nofile=65", "echo", "blocked" }, 1, "cannot raise the hard limit");
    support.tool(&.{ "/bin/prlimit", "--nofile=9:8", "echo", "blocked" }, 2, "usage: prlimit");
    support.tool(&.{ "/bin/prlimit", "--nofile=4", "missing-command" }, 127, "cannot run missing-command");
    support.tool(&.{ "/bin/prlimit", "--pid", "999999", "--cpu" }, 1, "process not found");
    support.tool(&.{ "/bin/prlimit", "--nofile=8:", "busybox", "softlimit", "-o", "5", "busybox", "sh", "-c", "ulimit -n" }, 0, "5\n");
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path|
        support.captureTool(&.{ "/bin/prlimit", "--nofile=7:", path, "sh", "-c", "ulimit -n; ulimit -Hn" }, null, 0, "7\n64\n", true);
    cater.io.writeAll(1, passed(98) ++ "Limit commands, prlimit, BusyBox ulimit and softlimit, errors and exit status\n");
}
