//! Userspace file and pipe acceptance. Each suite owns its descriptors.
//! The test disk carries one binary copy across the two kernel boots.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const neg = p.negErrno;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const capture = support.captureTool;

fn open(path: [*:0]const u8, flags: u32) i32 {
    const n = api.open(path, flags, 0o600);
    assert(n >= 0, "transfer: open");
    return @intCast(n);
}

fn close(fd: i32) void {
    assert(api.close(fd) == 0, "transfer: close");
}

fn pair() [2]i32 {
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "transfer: pipe");
    return fds;
}

fn expect(fd: i32, bytes: []const u8) void {
    var buf: [128]u8 = undefined;
    assert(api.read(fd, buf[0..bytes.len]) == bytes.len and std.mem.eql(u8, buf[0..bytes.len], bytes), "transfer: payload");
}

fn pipeState() void {
    const fds = pair();
    defer close(fds[0]);
    defer close(fds[1]);
    var a: p.Stat = undefined;
    var b: p.Stat = undefined;
    assert(api.fstat(fds[0], &a) == 0 and api.fstat(fds[1], &b) == 0 and a.st_ino == b.st_ino, "pipe: two inodes");
    assert(api.pipeCapacity(fds[0], null) == p.PIPE_BUF, "pipe: default size");
    assert(api.pipeCapacity(fds[1], 4097) == 8192 and api.pipeCapacity(fds[0], null) == 8192, "pipe: rounded capacity");
    assert(api.pipeCapacity(fds[0], 65537) == neg(.EPERM), "pipe: capacity limit");
    assert(api.vmsplice(fds[1], &.{ p.IoVec.input("CAT"), p.IoVec.input("ER") }, 0) == 5, "pipe: gather");
    var n: i32 = -1;
    assert(api.bytesAvailable(fds[1], &n) == 0 and n == 5, "pipe: available");
    const dir = cater.directory.open(p.AT_FDCWD, "/proc/self/fd") catch unreachable;
    defer close(dir);
    const info = cater.procfs.descriptor(dir, @intCast(fds[0])) catch unreachable;
    assert(info.pipe_size == 8192 and info.pipe_bytes == 5 and info.ino == a.st_ino, "pipe: fdinfo");
    var start: [2]u8 = .{ 0, 0 };
    var end: [3]u8 = undefined;
    const bad = [_]p.IoVec{ p.IoVec.output(&start), p.IoVec.input(support.ro_sentinel) };
    assert(api.readv(fds[0], &bad) == neg(.EFAULT) and start[0] == 0, "pipe: vector fault");
    assert(api.vmsplice(fds[0], &bad, 0) == neg(.EFAULT) and api.bytesAvailable(fds[0], &n) == 0 and n == 5, "pipe: vmsplice fault");
    assert(api.pipeCapacity(fds[0], 1) == 4096, "pipe: shrink");
    assert(api.vmsplice(fds[0], &.{ p.IoVec.output(&start), p.IoVec.output(&end) }, 0) == 5, "pipe: scatter");
    assert(std.mem.eql(u8, &start, "CA") and std.mem.eql(u8, &end, "TER"), "pipe: damaged during resize");
    assert(api.vmsplice(fds[0], &.{p.IoVec.output(&end)}, p.SPLICE_F_NONBLOCK) == neg(.EAGAIN), "pipe: empty");
}

fn ranges() void {
    const path = "/tmp/range-sdk";
    const fd = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    defer close(fd);
    const second = open(path, p.O_RDWR);
    defer close(second);
    assert(api.unlink(path, 0) == 0, "range: unlink");
    assert(api.write(fd, "0123456789") == 10, "range: seed");
    var a: i64 = 2;
    var b: i64 = 6;
    assert(api.copyFileRange(fd, &a, second, &b, 5, 0) == neg(.EINVAL), "range: overlap");
    assert(a == 2 and b == 6 and api.copyFileRange(fd, &a, fd, &b, 4, 0) == 4, "range: same description");
    assert(a == 6 and b == 10 and api.lseek(fd, 0, p.SEEK_CUR) == 10, "range: explicit positions");
    assert(api.syscall6(p.Sys.copy_file_range, @intCast(fd), @intFromPtr(&a), @intCast(second), @intFromPtr(support.ro_sentinel.ptr), 4, 0) == neg(.EFAULT), "range: output probe");
    assert(api.copyFileRange(second, null, fd, null, 4, 0) == 4 and api.lseek(second, 0, p.SEEK_CUR) == 4 and api.lseek(fd, 0, p.SEEK_CUR) == 14, "range: shared offsets");
    assert(api.lseek(second, 0, p.SEEK_SET) == 0, "range: rewind");
    expect(second, "01234523450123");
    a = 14;
    assert(api.copyFileRange(fd, &a, second, null, 32, 0) == 0 and a == 14, "range: EOF");
    a = -1;
    assert(api.copyFileRange(fd, &a, second, null, 4, 0) == neg(.EINVAL), "range: negative");
}

fn streams() void {
    const a = pair();
    const b = pair();
    defer close(a[0]);
    defer close(b[0]);
    defer close(b[1]);
    var socket: [2]i32 = undefined;
    assert(api.socketpair(p.AF_UNIX, p.SOCK_STREAM, 0, &socket) == 0, "splice: socketpair");
    defer close(socket[0]);
    defer close(socket[1]);
    assert(api.write(socket[1], "abcde") == 5, "splice: queue");
    assert(api.splice(socket[0], null, a[1], null, 32, 0) == 5, "splice: receive");
    assert(api.tee(a[0], a[1], 1, 0) == neg(.EINVAL), "splice: same pipe");
    assert(api.tee(a[0], b[1], 3, 0) == 3, "splice: duplicate");
    assert(api.splice(a[0], null, socket[0], null, 2, p.SPLICE_F_NONBLOCK) == 2, "splice: socket output");
    expect(socket[1], "ab");
    assert(api.splice(a[0], null, b[1], null, 5, 0) == 3, "splice: partial");
    expect(b[0], "abccde");
    assert(api.tee(a[0], b[1], 1, p.SPLICE_F_NONBLOCK) == neg(.EAGAIN), "splice: empty");
    assert(api.fcntl(a[0], p.F_GETFL, 0) & p.O_NONBLOCK == 0, "splice: leaked flags");
    close(a[1]);
    assert(api.splice(a[0], null, b[1], null, 3, 0) == 0 and api.tee(a[0], b[1], 1, 0) == 0, "splice: EOF");
}

fn commands(first: bool) void {
    const path = "/tmp/teelog";
    const payload = "abc\x00xyz\n";
    capture(&.{ "/bin/tee", path }, payload, 0, payload, true);
    capture(&.{ "/bin/tee", "-ai", "--", path }, "extra", 0, "extra", true);
    capture(&.{ "/bin/cat", path, "-" }, "stdin", 0, payload ++ "extrastdin", true);
    tool(&.{ "/bin/tee", "-x" }, 2, "usage:");
    capture(&.{ "/bin/tee", "/no/such/file", path }, "continued", 1, "continued", false);
    capture(&.{ "/bin/cat", path }, null, 0, "continued", true);
    tool(&.{ "/bin/sh", "-c", "/bin/cat /tmp/teelog >> /tmp/teelog" }, 1, "input is output");
    tool(&.{ "/bin/sh", "-c", "/bin/tee /tmp/teelog < /tmp/teelog" }, 1, "invalid output");
    capture(&.{ "/bin/cat", path }, null, 0, "continued", true);
    assert(api.unlink(path, 0) == 0, "tee: cleanup");
    const disk = "/data/xfer.bin";
    const source = "/tmp/xfer.bin";
    const fd = open(source, p.O_WRONLY | p.O_CREAT | p.O_EXCL);
    var buf: [1027]u8 = undefined;
    for (0..9) |index| {
        for (&buf, 0..) |*byte, i| byte.* = @truncate(i * 71 + index);
        assert(api.write(fd, &buf) == buf.len, "transfer: binary data");
    }
    close(fd);
    if (first) tool(&.{ "/bin/cp", source, disk }, 0, "");
    tool(&.{ "/bin/cmp", source, disk }, 0, "");
    assert(api.unlink(source, 0) == 0, "transfer: cleanup");
    if (!first) assert(api.unlink(disk, 0) == 0, "transfer: disk cleanup");
}

/// Verify both SDK and Linux clients on each side of the reboot.
pub fn run(first: bool) void {
    pipeState();
    cater.io.writeAll(1, passed(217) ++ "Pipe SDK, resize, shared identity, vector rollback and fdinfo\n");
    ranges();
    cater.io.writeAll(1, passed(218) ++ "Range copy SDK, file cursors, non-overlap, limits and offset probing\n");
    streams();
    cater.io.writeAll(1, passed(219) ++ "Splice SDK, duplicate, partial, stream reservations and EOF\n");
    commands(first);
    cater.io.writeAll(1, passed(220) ++ "Transfer tools, tee pipelines, append, cat and persistent binary copies\n");
    @import("network_support.zig").probe("--transfer-files", "transfer files passed\n");
    cater.io.writeAll(1, passed(221) ++ "Linux copy ranges, regular files, hard errors, overlapping descriptions and aliases\n");
    @import("network_support.zig").probe("--transfer-vectors", "transfer vectors passed\n");
    cater.io.writeAll(1, passed(222) ++ "Linux pipe vectors, faults, atomic publication, direction and capacity\n");
    @import("network_support.zig").probe("--transfer-streams", "transfer streams passed\n");
    cater.io.writeAll(1, passed(223) ++ "Linux splice streams, local sockets, duplication, queue pressure and shutdown\n");
    @import("network_support.zig").probe("--transfer-pressure", "transfer pressure passed\n");
    cater.io.writeAll(1, passed(224) ++ "Linux pipe contention, concurrent writers, resize and drain under pressure\n");
    @import("network_support.zig").probe("--transfer-limits", "transfer limits passed\n");
    cater.io.writeAll(1, passed(225) ++ "Linux transfer limits, partial writes, SIGXFSZ, broken endpoints and SIGPIPE\n");
    @import("network_support.zig").probe("--transfer-interrupt", "transfer interrupt passed\n");
    cater.io.writeAll(1, passed(226) ++ "Linux transfer interruption, blocked readers, full destinations, close and retry\n");
    @import("network_support.zig").probe("--transfer-race", "transfer race passed\n");
    cater.io.writeAll(1, passed(227) ++ "Linux transfer concurrency, parallel copies, shared positions and descriptor reuse\n");
    @import("network_support.zig").probe("--transfer-tcp", "transfer tcp passed\n");
    cater.io.writeAll(1, passed(228) ++ "Linux TCP splice, loopback, sendfile, nonblocking forwarding and half-close\n");
}
