//! Userspace file notification and log following acceptance. Each test
//! owns its paths, watches and child output pipes. Use actual readiness
//! records for synchronization so the scheduler may run children on any CPU.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const n = cater.abi.inotify;
const Reader = cater.notify.Reader;
const support = @import("test_support.zig");
const assert = support.assert;
const tool = support.tool;
const capture = support.captureTool;
const passed = support.passed;
const probe = @import("network_support.zig").probe;

fn open(path: [*:0]const u8, flags: u32) i32 {
    const fd = api.open(path, flags | p.O_CLOEXEC, 0o600);
    assert(fd >= 0, "notify: open");
    return @intCast(fd);
}

fn close(fd: i32) void {
    assert(api.close(fd) == 0, "notify: close");
}

fn write(fd: i32, data: []const u8) void {
    cater.io.writeFully(fd, data) catch assert(false, "notify: write");
}

fn remove(path: [*:0]const u8) void {
    assert(api.unlink(path, 0) == 0, "notify: unlink");
}

fn expect(reader: *Reader, wd: i32, mask: u32, name: []const u8) u32 {
    const e = (reader.next(0) catch unreachable) orelse {
        cater.io.eprint("missing watch {d} mask {x} {s}\n", .{ wd, mask, name });
        assert(false, "notify: missing event");
        unreachable;
    };
    if (wd != e.header.wd or mask != e.header.mask or !mem.eql(u8, name, e.name)) {
        cater.io.eprint("expected {d} {x} {s}, got {d} {x} {s}\n", .{ wd, mask, name, e.header.wd, e.header.mask, e.name });
        assert(false, "notify: event mismatch");
    }
    assert((e.header.cookie != 0) == (mask & n.IN_MOVE != 0), "notify: cookie");
    return e.header.cookie;
}

fn empty(reader: *Reader) void {
    assert((reader.next(0) catch unreachable) == null, "notify: extra event");
}

fn sdk() void {
    var reader = Reader.init() catch unreachable;
    defer reader.deinit();
    const root = "/tmp/notices";
    assert(api.mkdir(root, 0o700) == 0, "notify: directory");
    const wd = reader.add(root, n.IN_CREATE | n.IN_ONLYDIR) catch unreachable;
    assert((reader.next(std.time.ns_per_ms) catch unreachable) == null, "notify: empty timeout");
    var path_buf: [64]u8 = undefined;
    for (0..63) |i| {
        const path = std.fmt.bufPrintSentinel(&path_buf, root ++ "/item-{d}", .{i}, 0) catch unreachable;
        close(open(path, p.O_CREAT | p.O_EXCL | p.O_RDWR));
        _ = reader.add(path, n.IN_OPEN) catch unreachable;
    }
    var report: [48]u8 = undefined;
    const pid = std.fmt.bufPrintSentinel(&report, "{d}", .{api.getpid()}, 0) catch unreachable;
    tool(&.{ "/bin/pfiles", "-v", pid.ptr }, 0, "[64 watches, 2016 bytes] anon_inode:inotify");
    const dir = open("/proc/self/fd", p.O_RDONLY | p.O_DIRECTORY);
    const info = cater.procfs.descriptor(dir, @intCast(reader.fd)) catch unreachable;
    close(dir);
    assert(info.watches == 64 and info.notify_bytes == 2016, "notify: full descriptor snapshot");
    for (0..63) |i| {
        const path = std.fmt.bufPrintSentinel(&path_buf, root ++ "/item-{d}", .{i}, 0) catch unreachable;
        _ = expect(&reader, wd, n.IN_CREATE, path[root.len + 1 ..]);
        remove(path);
    }
    for (2..65) |id| _ = expect(&reader, @intCast(id), n.IN_IGNORED, "");
    reader.remove(wd) catch unreachable;
    _ = expect(&reader, wd, n.IN_IGNORED, "");
    empty(&reader);
    assert(api.unlink(root, p.AT_REMOVEDIR) == 0, "notify: directory cleanup");
}

fn transfers() void {
    const src = "/tmp/n-src";
    const dst = "/tmp/n-dst";
    const a = open(src, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    const b = open(dst, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    write(a, "transfer");
    var reader = Reader.init() catch unreachable;
    defer reader.deinit();
    const input = reader.add(src, n.IN_ACCESS) catch unreachable;
    const output = reader.add(dst, n.IN_MODIFY) catch unreachable;
    var pos: i64 = 0;
    assert(api.copyFileRange(a, &pos, b, null, 4, 0) == 4, "notify: range copy");
    _ = expect(&reader, output, n.IN_MODIFY, "");
    _ = expect(&reader, input, n.IN_ACCESS, "");
    assert(api.sendfile(b, a, &pos, 4) == 4, "notify: sendfile");
    _ = expect(&reader, output, n.IN_MODIFY, "");
    _ = expect(&reader, input, n.IN_ACCESS, "");
    assert(api.sendfile(b, a, &pos, 4) == 0, "notify: end of input");
    empty(&reader);
    var pipe: [2]i32 = undefined;
    assert(api.pipe2(&pipe, 0) == 0, "notify: pipe");
    pos = 0;
    assert(api.splice(a, &pos, pipe[1], null, 8, 0) == 8, "notify: splice in");
    _ = expect(&reader, input, n.IN_ACCESS, "");
    assert(api.splice(pipe[0], null, b, null, 8, 0) == 8, "notify: splice out");
    _ = expect(&reader, output, n.IN_MODIFY, "");
    close(pipe[0]);
    close(pipe[1]);
    close(a);
    close(b);
    empty(&reader);
    remove(src);
    remove(dst);
}

fn disk(first: bool) void {
    const dir = "/data/notice";
    const old = dir ++ "/input file.txt";
    const new = dir ++ "/saved data.txt";
    var reader = Reader.init() catch unreachable;
    defer reader.deinit();
    if (first) assert(api.mkdir(dir, 0o700) == 0, "notify: FAT directory");
    const parent = reader.add(dir, n.IN_CREATE | n.IN_MOVE | n.IN_DELETE | n.IN_MODIFY) catch unreachable;
    if (first) {
        const fd = open(old, p.O_RDWR | p.O_CREAT | p.O_TRUNC | p.O_EXCL);
        _ = expect(&reader, parent, n.IN_CREATE, "input file.txt");
        empty(&reader);
        const inode = reader.add(old, n.IN_MOVE_SELF | n.IN_MODIFY) catch unreachable;
        assert(api.unlink(old, 0) == p.negErrno(.EBUSY), "notify: failed FAT unlink");
        empty(&reader);
        assert(api.rename(old, new) == 0, "notify: FAT move");
        const cookie = expect(&reader, parent, n.IN_MOVED_FROM, "input file.txt");
        assert(expect(&reader, parent, n.IN_MOVED_TO, "saved data.txt") == cookie, "notify: FAT pair");
        _ = expect(&reader, inode, n.IN_MOVE_SELF, "");
        assert((reader.add(dir ++ "/SAVED DATA.TXT", n.IN_MODIFY) catch unreachable) == inode, "notify: FAT case");
        write(fd, "persistent");
        _ = expect(&reader, parent, n.IN_MODIFY, "saved data.txt");
        _ = expect(&reader, inode, n.IN_MODIFY, "");
        assert(api.fsync(fd) == 0, "notify: FAT fsync");
        close(fd);
        empty(&reader);
    } else {
        const inode = reader.add(new, n.IN_ACCESS | n.IN_DELETE_SELF) catch unreachable;
        tool(&.{ "/bin/tail", "-c", "4", new }, 0, "tent");
        _ = expect(&reader, inode, n.IN_ACCESS, "");
        remove(new);
        _ = expect(&reader, inode, n.IN_DELETE_SELF, "");
        _ = expect(&reader, inode, n.IN_IGNORED, "");
        _ = expect(&reader, parent, n.IN_DELETE, "saved data.txt");
        assert(api.unlink(dir, p.AT_REMOVEDIR) == 0, "notify: FAT directory cleanup");
        _ = expect(&reader, parent, n.IN_IGNORED, "");
        empty(&reader);
    }
}

const Child = struct {
    pid: i32,
    fd: i32,

    fn start(args: [:null]const ?[*:0]const u8) Child {
        var pipe: [2]i32 = undefined;
        assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "notify: child pipe");
        const pid = api.fork();
        assert(pid >= 0, "notify: child fork");
        if (pid == 0) {
            if (api.dup3(pipe[1], 1, 0) != 1 or api.dup3(pipe[1], 2, 0) != 2) api.exitGroup(126);
            const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
            _ = api.execve(args[0].?, args.ptr, &envp);
            api.exitGroup(127);
        }
        close(pipe[1]);
        return .{ .pid = @intCast(pid), .fd = pipe[0] };
    }

    fn output(self: Child, expected: []const u8) void {
        var buf: [512]u8 = undefined;
        var used: usize = 0;
        var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
        while (used < expected.len) {
            if (api.poll(&fds, 3000) != 1) break;
            const count = api.read(self.fd, buf[used..expected.len]);
            if (count <= 0) break;
            used += @intCast(count);
        }
        if (!mem.eql(u8, buf[0..used], expected)) {
            cater.io.eprint("child {d} expected '{s}' got '{s}'\n", .{ self.pid, expected, buf[0..used] });
            assert(false, "notify: command output");
        }
    }

    fn ready(self: Child) void {
        var path: [64]u8 = undefined;
        var buf: [1024]u8 = undefined;
        for (0..500) |_| {
            for (0..16) |fd| {
                const name = std.fmt.bufPrintSentinel(&path, "/proc/{d}/fdinfo/{d}", .{ self.pid, fd }, 0) catch unreachable;
                const text = cater.procfs.readFile(p.AT_FDCWD, name, &buf) catch continue;
                if (mem.indexOf(u8, text, "inotify wd:") != null) return;
            }
            _ = api.nanosleep(&.{ .tv_nsec = std.time.ns_per_ms });
        }
        var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
        if (api.poll(&fds, 0) > 0) {
            const got = api.read(self.fd, &buf);
            if (got > 0) cater.io.eprint("inotifyd: {s}\n", .{buf[0..@intCast(got)]});
        }
        assert(false, "notify: child watch setup");
    }

    fn finish(self: Child, stop: bool) void {
        if (stop) assert(api.kill(@intCast(self.pid), p.SIGTERM) == 0, "notify: terminate follower");
        var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
        assert(api.poll(&fds, 3000) == 1, "notify: child exit");
        var extra: [64]u8 = undefined;
        const got = api.read(self.fd, &extra);
        if (got > 0) cater.io.eprint("child extra '{s}'\n", .{extra[0..@intCast(got)]});
        assert(got == 0, "notify: extra child output");
        close(self.fd);
        var status: i32 = -1;
        assert(api.wait4(self.pid, &status, 0) == self.pid, "notify: child wait");
        assert(status == (if (stop) @as(i32, p.SIGTERM) else 0), "notify: child status");
    }
};

fn commands() void {
    tool(&.{ "/bin/inotify", "-t", "1ms", "-e", "create", "/tmp" }, 124, "");
    tool(&.{ "/bin/inotify", "-e", "ignored", "/tmp" }, 2, "usage:");
    tool(&.{ "/bin/inotify", "-n", "0", "/tmp" }, 2, "usage:");
    tool(&.{ "/bin/inotify", "/tmp/no-monitor" }, 1, "Missing");
    const root = "/tmp/events";
    const file = root ++ "/log";
    assert(api.mkdir(root, 0o700) == 0, "notify: commands directory");
    const child = Child.start(&.{ "/bin/inotify", "-v", "-n", "2", "-e", "create,delete", "-t", "3s", root, root });
    child.output("watch 1 " ++ root ++ "\n");
    close(open(root ++ "/row\n2", p.O_CREAT | p.O_RDWR));
    remove(root ++ "/row\n2");
    child.output("1 create 0 " ++ root ++ "/row\\x0a2\n1 delete 0 " ++ root ++ "/row\\x0a2\n");
    child.finish(false);
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |image| {
        const busy = Child.start(&.{ image, "inotifyd", "-", root ++ ":ndx" });
        busy.ready();
        close(open(file, p.O_CREAT | p.O_RDWR));
        remove(file);
        assert(api.unlink(root, p.AT_REMOVEDIR) == 0, "notify: remove directory");
        busy.output("n\t" ++ root ++ "\tlog\nd\t" ++ root ++ "\tlog\nx\t" ++ root ++ "\n");
        busy.finish(false);
        if (mem.eql(u8, mem.span(image), "/bin/busybox"))
            assert(api.mkdir(root, 0o700) == 0, "notify: recreate directory");
    }
}

fn selections() void {
    const tail = "/bin/tail";
    const lines = "one\ntwo\nlast";
    capture(&.{ tail, "-n", "2" }, lines, 0, "two\nlast", true);
    capture(&.{ tail, "-n+2", "-" }, lines, 0, "two\nlast", true);
    capture(&.{ tail, "-c", "4" }, lines, 0, "last", true);
    capture(&.{ tail, "-c+2" }, "\x00ab\x00c", 0, "ab\x00c", true);
    capture(&.{ tail, "-1" }, "\nsecond\n\n", 0, "\n", true);
    capture(&.{ tail, "-n0" }, lines, 0, "", true);
    tool(&.{ tail, "-F", "-" }, 2, "usage:");
    tool(&.{ tail, "-n", "bad" }, 2, "usage:");
    const path = "/tmp/end-lines";
    const fd = open(path, p.O_CREAT | p.O_RDWR);
    var block: [4096]u8 = @splat('x');
    block[4095] = '\n';
    for (0..12) |_| write(fd, &block);
    write(fd, lines);
    close(fd);
    capture(&.{ tail, "-3", path }, null, 0, lines, true);
    capture(&.{ tail, "-n", "+14", path }, null, 0, "two\nlast", true);
    capture(&.{ tail, "-c4", "-q", path, path }, null, 0, "lastlast", true);
    capture(&.{ tail, "-v", "-c4", path }, null, 0, "==> " ++ path ++ " <==\nlast", true);
    capture(&.{ "/bin/sh", "-c", "cat " ++ path ++ " | tail -n 3" }, null, 0, lines, true);
    capture(&.{ "/bin/sh", "-c", "cat " ++ path ++ " | tail -c 5" }, null, 0, "\nlast", true);
    remove(path);
}

fn descriptor() void {
    const path = "/tmp/watch-log";
    const previous = "/tmp/watch-old";
    const fd = open(path, p.O_CREAT | p.O_RDWR | p.O_APPEND);
    write(fd, "old\n");
    const child = Child.start(&.{ "/bin/tail", "-v", "-f", "-n0", path });
    child.output("==> " ++ path ++ " <==\n");
    write(fd, "next\n");
    child.output("next\n");
    assert(api.rename(path, previous) == 0, "tail: move open inode");
    const replacement = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    write(replacement, "wrong\n");
    close(replacement);
    write(fd, "retained\n");
    child.output("retained\n");
    assert(api.ftruncate(fd, 0) == 0, "tail: truncate");
    child.output("tail: file truncated\n");
    write(fd, "new\n");
    child.output("new\n");
    child.finish(true);
    close(fd);
    remove(previous);
    remove(path);
}

fn rotation() void {
    const path = "/tmp/name-log";
    const previous = "/tmp/name-old";
    const child = Child.start(&.{ "/bin/tail", "-v", "-F", "-n0", path });
    child.output("==> " ++ path ++ " <==\n");
    const fd = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    write(fd, "created\n");
    child.output("created\n");
    assert(api.rename(path, previous) == 0, "tail: rotation");
    const replacement = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    write(replacement, "rotated\n");
    child.output("rotated\n");
    write(fd, "stale\n");
    write(replacement, "latest\n");
    child.output("latest\n");
    close(fd);
    close(replacement);
    remove(previous);
    remove(path);
    const again = open(path, p.O_RDWR | p.O_CREAT | p.O_EXCL);
    write(again, "again\n");
    child.output("again\n");
    child.finish(true);
    close(again);
    remove(path);
}

/// Exercise both SDK utilities and both Linux runtimes on every boot.
pub fn run(first: bool) void {
    sdk();
    cater.io.writeAll(1, passed(241) ++ "File notification SDK, timeouts, 64 watches and complete descriptor reports\n");
    transfers();
    cater.io.writeAll(1, passed(242) ++ "File activity, range transfers, splice and sendfile\n");
    disk(first);
    cater.io.writeAll(1, passed(243) ++ "Persistent notifications, FAT32 moves, failed unlink and fresh watches\n");
    commands();
    cater.io.writeAll(1, passed(244) ++ "File event commands, native monitor, escaped names and BusyBox inotifyd\n");
    selections();
    cater.io.writeAll(1, passed(245) ++ "Tail selections, file boundaries, pipe chunks, binary suffixes and start offsets\n");
    descriptor();
    cater.io.writeAll(1, passed(246) ++ "Tail descriptor following, retained identity and truncation\n");
    rotation();
    cater.io.writeAll(1, passed(247) ++ "Tail name following, missing files, rotation and repeated replacement\n");
    probe("--notify-api", "notify api passed\n");
    cater.io.writeAll(1, passed(248) ++ "Linux notification setup, flags, masks, aliases and one-shot events\n");
    probe("--notify-io", "notify io passed\n");
    cater.io.writeAll(1, passed(249) ++ "Linux inode activity, truncate, timestamps, directory reads and close\n");
    probe("--notify-moves", "notify moves passed\n");
    cater.io.writeAll(1, passed(250) ++ "Linux notification moves, paired cookies, replacement and unlink\n");
    probe("--notify-records", "notify records passed\n");
    cater.io.writeAll(1, passed(251) ++ "Notification records, scatter, copy rollback, FIONREAD and fdinfo\n");
    probe("--notify-handoff", "notify handoff passed\n");
    cater.io.writeAll(1, passed(252) ++ "Notification handoff, queued rights, fork and epoll rearm\n");
    probe("--notify-capacity", "notify capacity passed\n");
    cater.io.writeAll(1, passed(253) ++ "Notification capacity, instance limits, overflow, coalescing and recovery\n");
    probe("--notify-race", "notify race passed\n");
    cater.io.writeAll(1, passed(254) ++ "Concurrent notification readers, unique delivery and descriptor sharing\n");
    probe("--notify-signals", "notify signals passed\n");
    cater.io.writeAll(1, passed(255) ++ "Notification signals, interrupted reads and restart\n");
    probe("--notify-lifetime", "notify lifetime passed\n");
    cater.io.writeAll(1, passed(256) ++ "Notification lifetime, close-on-exec, inherited queues and removal\n");
}
