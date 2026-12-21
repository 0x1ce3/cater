//! Userspace timestamp acceptance. The first boot writes a self-describing
//! FAT32 record. The second checks its metadata before reading the contents
//! and removes the fixtures. All other commands use private paths.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const tool = support.tool;
const capture = support.captureTool;
const passed = support.passed;

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        capture(&.{ path, flag }, null, 0, expected, true);
}

fn remove(path: [*:0]const u8, directory: bool) void {
    assert(api.unlink(path, if (directory) p.AT_REMOVEDIR else 0) == 0, "file times: cleanup");
}

fn tools() void {
    const a = "/tmp/file-time-source";
    const b = "/tmp/file-time-target";
    var st: p.Stat = undefined;
    capture(&.{ "/bin/touch", "-c", a }, null, 0, "", true);
    assert(api.stat(a, &st) == p.negErrno(.ENOENT), "file times: no create");
    tool(&.{ "/bin/touch", "-d", "2100-02-29", a }, 2, "InvalidTime");
    assert(api.stat(a, &st) == p.negErrno(.ENOENT), "file times: bad input created a file");
    capture(&.{ "/bin/touch", "-d", "2000-02-29T00:00:01.123456789Z", a }, null, 0, "", true);
    capture(&.{ "/bin/touch", "-a", "-d", "@123", a }, null, 0, "", true);
    capture(&.{ "/bin/touch", "-r", a, b }, null, 0, "", true);
    capture(&.{ "/bin/stat", "-c", "%X %Y %s", b }, null, 0, "123 951782401 0\n", true);
    tool(&.{ "/bin/stat", b }, 0, "2000-02-29 00:00:01.123456789 +0000");
    capture(&.{ "/bin/date", "-r", b, "+%FT%T.%NZ" }, null, 0, "2000-02-29T00:00:01.123456789Z\n", true);
    tool(&.{ "/bin/ls", "-lu", a }, 0, "1970-01-01 00:02:03");
    tool(&.{ "/bin/ls", "-l", b }, 0, "2000-02-29 00:00:01");
    tool(&.{ "/bin/ls", "-ld", "/tmp" }, 0, "d ");
    capture(&.{ "/bin/touch", "-m", "-d", "@-0.125", a, b }, null, 0, "", true);
    capture(&.{ "/bin/stat", "-c", "%X %Y", a, b }, null, 0, "123 -1\n123 -1\n", true);
    tool(&.{ "/bin/touch", "-d", "@1", "-r", a, b }, 2, "usage: touch");
    tool(&.{ "/bin/stat", "-c", "%?", b }, 2, "InvalidFormat");
    tool(&.{ "/bin/touch", "/etc/motd" }, 1, "touch:");
    remove(a, false);
    remove(b, false);
}

fn tree() void {
    const src = "/tmp/date-source";
    const dst = "/data/date-copy";
    const leaf = "/child/note";
    assert(api.mkdir(src, 0o755) == 0 and api.mkdir(src ++ "/child", 0o755) == 0, "file times: source tree");
    capture(&.{ "/bin/touch", "-d", "@951782405.125", src ++ leaf, src ++ "/child", src }, null, 0, "", true);
    capture(&.{ "/bin/cp", "-rp", src, dst }, null, 0, "", true);
    capture(&.{ "/bin/stat", "-c", "%X %Y", dst, dst ++ "/child", dst ++ leaf }, null, 0, "951782400 951782404\n951782400 951782404\n951782400 951782404\n", true);
    capture(&.{ "/bin/cp", "--preserve=timestamps", dst ++ leaf, src ++ "/copy" }, null, 0, "", true);
    capture(&.{ "/bin/stat", "-c", "%X %Y", src ++ "/copy" }, null, 0, "951782400 951782404\n", true);
    remove(src ++ "/copy", false);
    inline for (.{ src, dst }) |root| {
        remove(root ++ leaf, false);
        remove(root ++ "/child", true);
        remove(root, true);
    }
}

fn busybox() void {
    const path = "/tmp/time-busybox";
    inline for (.{ "/bin/busybox", "/usr/bin/busybox" }) |bb| {
        capture(&.{ bb, "touch", "-d", "2000-02-29 00:00:01", path }, null, 0, "", true);
        capture(&.{ "/bin/stat", "-c", "%X %Y", path }, null, 0, "951782401 951782401\n", true);
        capture(&.{ "/bin/touch", "-a", "-d", "@456", path }, null, 0, "", true);
        capture(&.{ bb, "stat", "-c", "%X %Y", path }, null, 0, "456 951782401\n", true);
        capture(&.{ bb, "date", "-u", "-r", path, "+%F" }, null, 0, "2000-02-29\n", true);
        remove(path, false);
    }
}

fn persistent(first: bool) void {
    const dir = "/data/UTC dates";
    const path = dir ++ "/Leap day entry.bin";
    const temp = "/data/time-staging";
    const mask = p.STATX_BASIC_STATS | p.STATX_BTIME;
    const times = [2]p.Timespec{ .{ .tv_sec = 951_820_002 }, .{ .tv_sec = 2_147_483_649, .tv_nsec = 999_000_000 } };
    var sx: p.Statx = undefined;
    if (first) {
        assert(api.mkdir(dir, 0o755) == 0, "file times: make directory");
        const raw = api.open(temp, p.O_WRONLY | p.O_CREAT | p.O_EXCL, 0o600);
        assert(raw >= 0, "file times: create record");
        const fd: i32 = @intCast(raw);
        assert(api.statx(fd, null, p.AT_EMPTY_PATH, mask, &sx) == 0 and sx.stx_mask & p.STATX_BTIME != 0, "file times: creation");
        const data = std.mem.asBytes(&sx.stx_btime);
        assert(api.write(fd, data) == data.len and api.futimens(fd, &times) == 0, "file times: save dates");
        assert(api.rename(temp, path) == 0 and api.fsync(fd) == 0 and api.close(fd) == 0, "file times: publish");
        assert(api.utimensat(p.AT_FDCWD, dir, &times, 0) == 0, "file times: directory dates");
    }
    inline for (.{ dir, path }) |name| {
        assert(api.statx(p.AT_FDCWD, name, 0, mask, &sx) == 0 and sx.stx_mask == mask, "file times: statx");
        assert(sx.stx_atime.tv_sec == 951_782_400 and sx.stx_atime.tv_nsec == 0, "file times: access date");
        assert(sx.stx_mtime.tv_sec == 2_147_483_648 and sx.stx_mtime.tv_nsec == 0, "file times: modification date");
    }
    if (first) return;
    const raw = api.open(path, p.O_RDONLY, 0);
    assert(raw >= 0, "file times: reopen");
    const fd: i32 = @intCast(raw);
    var saved: p.StatxTimestamp = undefined;
    const data = std.mem.asBytes(&saved);
    assert(api.read(fd, data) == data.len and api.close(fd) == 0, "file times: read record");
    assert(std.meta.eql(sx.stx_btime, saved), "file times: birth changed across remount");
    remove(path, false);
    remove(dir, true);
}

/// Verify Linux, SDK and command observations against one VFS implementation.
pub fn run(first: bool) void {
    probe("--file-times", "musl file times, relative paths, read, write, truncate and unlink passed\n");
    cater.io.writeAll(1, passed(156) ++ "File times, relative lookup, read, write, truncate and unlink\n");
    probe("--file-time-errors", "musl timestamp omissions, statx flags, links, faults and read-only files passed\n");
    cater.io.writeAll(1, passed(157) ++ "File time errors, omitted fields, statx flags, links and faults\n");
    probe("--file-time-race", "musl concurrent timestamp pairs across retained descriptions passed\n");
    cater.io.writeAll(1, passed(158) ++ "Concurrent timestamp pairs, retained and independent descriptions\n");
    probe("--fat-times", "musl FAT32 granularity, range, mappings and stable timestamps passed\n");
    cater.io.writeAll(1, passed(159) ++ "FAT32 time fields, range, granularity, aliases and mapped writeback\n");
    tools();
    cater.io.writeAll(1, passed(160) ++ "File time commands, touch, references, stat, date and ls\n");
    tree();
    cater.io.writeAll(1, passed(161) ++ "Timestamp copies, recursive traversal and preserved directory times\n");
    busybox();
    cater.io.writeAll(1, passed(162) ++ "BusyBox timestamps, cross-reading and selective updates\n");
    persistent(first);
    cater.io.writeAll(1, passed(163) ++ "Persistent timestamps, birth, access and modification across reboot\n");
}
