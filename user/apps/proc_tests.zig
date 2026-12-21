//! Userspace process inspection acceptance. Only the controller owns the
//! test fds. Spawned commands borrow copies and each worker is reaped before
//! the next observation of the process tree.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const fs = cater.procfs;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const capture = support.captureTool;

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        capture(&.{ path, flag }, null, 0, expected, true);
}

fn small(result: anyerror![]const u8) bool {
    _ = result catch |err| return err == error.BufferTooSmall;
    return false;
}

fn badInfo(bytes: []const u8) bool {
    _ = fs.Descriptor.parse(bytes) catch |err| return err == error.InvalidRecord;
    return false;
}

fn sdk() void {
    var native: cater.abi.native.SysInfo = undefined;
    var info: p.SysInfo = undefined;
    assert(cater.native.sysInfo(&native) == 0 and api.sysinfo(&info) == 0, "procfs: sysinfo");
    assert(info.totalram == native.total_frames * 4096 and info.freeram <= info.totalram and
        info.mem_unit == 1 and info.uptime >= native.uptime_us / 1_000_000 and info.procs > 0, "procfs: memory and time");
    var buf: [128]u8 = undefined;
    const root = cater.directory.open(p.AT_FDCWD, "/proc/self") catch -1;
    assert(root >= 0, "procfs: root");
    defer _ = api.close(root);
    assert(small(fs.readFile(root, "comm", buf[0..0])) and small(fs.readFile(root, "comm", buf[0..5])), "procfs: short read");
    assert(std.mem.eql(u8, fs.readFile(root, "comm", buf[0..6]) catch "", "utest\n"), "procfs: exact fill");
    assert(std.mem.eql(u8, fs.readFile(root, "cmdline", &buf) catch "", "/bin/utest\x00"), "procfs: binary arguments");
    assert(small(fs.readLink(root, "exe", buf[0..10])), "procfs: truncated link");
    assert(std.mem.eql(u8, fs.readLink(root, "exe", buf[0..11]) catch "", "/bin/utest"), "procfs: complete link");
    const record = fs.Descriptor.parse("ino: 18\nmnt_id:\t5\nflags: 010\npos: 27\n") catch unreachable;
    assert(record.ino == 18 and record.pos == 27 and record.flags == 8, "procfs: order and octal");
    assert(badInfo("flags: 08\npos: 3\nino: 1") and badInfo("pos: 0\nflags: 2\n") and
        badInfo("pos: 0\nflags: 2\nino: 5\nino: 6\n"), "procfs: invalid fdinfo");
    const dir = cater.directory.open(root, "fd") catch -1;
    assert(dir >= 0, "procfs: fd directory");
    defer _ = api.close(dir);
    var stat: p.Stat = undefined;
    const desc = fs.descriptor(dir, 1) catch unreachable;
    assert(api.fstat(1, &stat) == 0 and desc.ino == stat.st_ino and
        desc.flags & p.O_ACCMODE != p.O_RDONLY, "procfs: output inode and flags");
}

fn inventory() void {
    const command = "/bin/pfiles";
    tool(&.{command}, 0, " 1 pipe:[");
    tool(&.{ command, "-v", "0" }, 0, "POS    FLAGS");
    tool(&.{ command, "-v", "1" }, 0, "/dev/console");
    tool(&.{ command, "4294967295" }, 1, "pfiles: pid");
    tool(&.{ command, "--bad" }, 2, "usage: pfiles");
    tool(&.{ command, "4294967296" }, 2, "usage: pfiles");
    const path = "/tmp/inspect-\x1b[31m\n";
    const fd = api.open(path, p.O_CREAT | p.O_EXCL | p.O_RDWR | p.O_CLOEXEC, 0o600);
    assert(fd >= 0, "procfs: create odd file name");
    tool(&.{ command, "-v", "1" }, 0, "/tmp/inspect-\\x1b[31m\\x0a\n");
    assert(api.close(@intCast(fd)) == 0 and api.unlink(path, 0) == 0, "procfs: clean odd name");
}

fn busybox() void {
    inline for (.{ "/bin/busybox", "/usr/bin/busybox" }) |bb| {
        tool(&.{ bb, "ps", "-T", "-o", "pid,ppid,comm,args" }, 0, "/bin/utest");
        tool(&.{ bb, "ps", "-o", "pid,etime,comm" }, 0, "0:0");
        capture(&.{ bb, "pidof", "utest" }, null, 0, "1\n", true);
        capture(&.{ bb, "pgrep", "-l", "utest" }, null, 0, "1 /bin/utest\n", true);
        tool(&.{ bb, "pstree" }, 0, "utest---busybox");
        tool(&.{ bb, "lsof" }, 0, "1\t/bin/utest\t0\t/dev/console\n");
        capture(&.{ bb, "readlink", "/proc/self/exe" }, null, 0, bb ++ "\n", true);
    }
}

/// Exercise the Linux and Cater interfaces against the same mounted namespace.
pub fn run() void {
    probe("--procfs", "musl procfs directories, records and links passed\n");
    cater.io.writeAll(1, passed(134) ++ "Procfs directories, Linux records, symlinks and sysinfo\n");
    probe("--proc-fds", "musl procfs descriptor links and snapshots passed\n");
    cater.io.writeAll(1, passed(135) ++ "Descriptor links, file positions, pipes, sockets and events\n");
    probe("--proc-life", "musl procfs fork, exec, stop and retained exit records passed\n");
    cater.io.writeAll(1, passed(136) ++ "Process retirement, retained records, fork, exec and zombie status\n");
    probe("--proc-threads", "musl procfs thread aliases, masks and retirement passed\n");
    cater.io.writeAll(1, passed(137) ++ "Thread directories, thread-self, CPU affinity and signal masks\n");
    probe("--proc-race", "musl procfs descriptor replacement and process reuse passed\n");
    cater.io.writeAll(1, passed(138) ++ "Procfs concurrency, descriptor replacement and process slot reuse\n");
    sdk();
    cater.io.writeAll(1, passed(139) ++ "Procfs SDK, exact read bounds, sysinfo and fdinfo fields\n");
    inventory();
    cater.io.writeAll(1, passed(140) ++ "Descriptor inventory, pipes, file name escaping and command errors\n");
    busybox();
    cater.io.writeAll(1, passed(141) ++ "BusyBox process views, ps, pidof, pgrep, pstree, lsof and readlink\n");
}
