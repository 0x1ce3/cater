//! Linux ABI integration suites. The U-mode test process runs each suite
//! sequentially and reaps all children before advancing to the next one.

const harness = @import("command.zig");
const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const support = @import("support.zig");
const greeting = support.greeting;
const captureTool = harness.captureTool;
const passed = support.passed;
const assert = support.assert;
const ro_sentinel = support.ro_sentinel;
const tool = harness.tool;

/// Exercise Linux programs alongside the native Cater tests.
pub fn run() void {
    suite36Linux();
    suite37BusyBox();
    suite38Shell();
    suite39Signals();
    suite40Entropy();
    suite41Linking();
    suite42Protection();
}

fn suite36Linux() void {
    const api = cater.posix;
    captureTool(&.{ "/bin/musl-test", "two words", "" }, null, 0, "musl-test passed\n", true);
    assert(api.gettid() == api.getpid() and api.getuid() == api.geteuid() and api.getgid() == api.getegid(), "suite36: identity");
    var size: posix.Winsize = undefined;
    assert(api.windowSize(1, &size) == 0 and size.cols == 80 and size.rows == 24, "suite36: console size");
    assert(api.windowSize(-1, &size) == posix.negErrno(.EBADF), "suite36: invalid descriptor");
    assert(api.syscall3(posix.Sys.ioctl, 1, posix.TIOCGWINSZ, 0) == posix.negErrno(.EFAULT), "suite36: ioctl usercopy");
    var mask: u64 = 0x40201;
    assert(api.sigprocmask(posix.SIG_SETMASK, &mask, &mask) == 0 and mask == 0, "suite36: signal mask exchange");
    assert(api.syscall4(posix.Sys.rt_sigprocmask, posix.SIG_SETMASK, @intFromPtr(&mask), 1, 8) == posix.negErrno(.EFAULT), "suite36: mask usercopy");
    assert(api.sigprocmask(posix.SIG_SETMASK, &mask, &mask) == 0 and mask == 0x201, "suite36: mask after fault");
    assert(api.syscall4(posix.Sys.rt_sigprocmask, 0, 0, 0, 4) == posix.negErrno(.EINVAL), "suite36: signal set size");
    const old = api.umask(0o077);
    assert(old == 0o022 and api.mkdir("/tmp/private", 0o777) == 0, "suite36: umask");
    var st: posix.Stat = undefined;
    assert(api.stat("/tmp/private", &st) == 0 and st.st_mode & 0o777 == 0o700, "suite36: private mode");
    assert(api.umask(@intCast(old)) == 0o077 and api.unlink("/tmp/private", posix.AT_REMOVEDIR) == 0, "suite36: restore umask");

    const src: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    var pipe: [2]i32 = undefined;
    assert(src >= 0 and api.pipe2(&pipe, posix.O_NONBLOCK) == 0, "suite36: pipe");
    assert(api.windowSize(pipe[0], &size) == posix.negErrno(.ENOTTY), "suite36: pipe size");
    var offset: i64 = -1;
    assert(api.sendfile(pipe[1], src, &offset, 3) == posix.negErrno(.EINVAL), "suite36: negative offset");
    assert(api.syscall4(posix.Sys.sendfile, @intCast(pipe[1]), @intCast(src), @intFromPtr(ro_sentinel.ptr), 3) == posix.negErrno(.EFAULT), "suite36: read-only offset");
    offset = 11;
    assert(api.sendfile(pipe[1], src, &offset, 5) == 5 and offset == 16, "suite36: explicit offset");
    assert(api.lseek(src, 0, posix.SEEK_CUR) == 0 and api.sendfile(pipe[1], src, null, 7) == 7, "suite36: implicit offset");
    var buf: [32]u8 = undefined;
    assert(api.read(pipe[0], &buf) == 12 and mem.eql(u8, buf[0..12], "CaterWelcome"), "suite36: sendfile bytes");
    assert(api.close(pipe[0]) == 0 and api.sendfile(pipe[1], src, null, 2) == posix.negErrno(.EPIPE), "suite36: broken pipe");
    assert(api.lseek(src, 0, posix.SEEK_CUR) == 7 and api.close(pipe[1]) == 0 and api.close(src) == 0, "suite36: failed sendfile consumed input");

    // The parent's and child's sendfile calls share a cursor but use
    // separate pipes. Each half must arrive once, in either scheduling order.
    const shared: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    var left: [2]i32 = undefined;
    var right: [2]i32 = undefined;
    assert(shared >= 0 and api.pipe2(&left, 0) == 0 and api.pipe2(&right, 0) == 0, "suite36: shared input");
    const half = @divExact(greeting.len, 2);
    const child = api.fork();
    assert(child >= 0, "suite36: fork");
    if (child == 0) api.exitGroup(if (api.sendfile(left[1], shared, null, half) == half) 0 else 1);
    assert(api.sendfile(right[1], shared, null, half) == half, "suite36: parent transfer");
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0, "suite36: child transfer");
    assert(api.close(left[1]) == 0 and api.close(right[1]) == 0, "suite36: close writers");
    assert(api.read(left[0], buf[0..half]) == half and api.read(right[0], buf[half..greeting.len]) == half, "suite36: shared reads");
    assert(mem.eql(u8, buf[0..greeting.len], greeting) or
        (mem.eql(u8, buf[0..half], greeting[half..]) and mem.eql(u8, buf[half..greeting.len], greeting[0..half])), "suite36: duplicate input");
    assert(api.close(shared) == 0 and api.close(left[0]) == 0 and api.close(right[0]) == 0, "suite36: close readers");

    const too_long: [256:0]u8 = @splat('x');
    const large_env = [_:null]?[*:0]const u8{&too_long};
    const too_many: [33:null]?[*:0]const u8 = @splat("a");
    const env = [_:null]?[*:0]const u8{};
    assert(api.execve("/bin/echo", &env, &large_env) == posix.negErrno(.E2BIG), "suite36: oversized env string");
    assert(api.execve("/bin/echo", &too_many, &env) == posix.negErrno(.E2BIG), "suite36: oversized argv");
    assert(api.execve("/etc/motd", &env, &env) == posix.negErrno(.ENOEXEC), "suite36: malformed ELF");
    cater.io.writeAll(1, passed(36) ++ "Linux musl startup, TLS, floating point, fork, exec and sendfile\n");
}

fn suite37BusyBox() void {
    const api = cater.posix;
    const bb = "/bin/busybox";
    const dir = "/tmp/linux";
    const src = dir ++ "/source.bin";
    const disk = "/data/linux.bin";
    const copy = dir ++ "/copy.bin";
    const motd = dir ++ "/greeting";
    var st: posix.Stat = undefined;
    const first = api.stat(disk, &st) == posix.negErrno(.ENOENT);
    assert(api.mkdir(dir, 0o755) == 0, "suite37: mkdir");
    captureTool(&.{ bb, "echo", "two words", "Cater" }, null, 0, "two words Cater\n", true);
    captureTool(&.{ bb, "cat" }, "stdin\x00pipe\n", 0, "stdin\x00pipe\n", true);
    tool(&.{ bb, "cp", "/etc/motd", motd }, 0, "");
    captureTool(&.{ bb, "ls", "-1", dir }, null, 0, "greeting\n", true);
    captureTool(&.{ bb, "cat", motd }, null, 0, greeting, true);
    tool(&.{ bb, "cat", "/tmp/linux/missing" }, 1, "No such file or directory");
    tool(&.{ bb, "cp", "/tmp/linux/missing", motd }, 1, "No such file or directory");

    // Cross two sendfile boundaries and verify the final short chunk with the
    // independent Cater comparator, including after journal replay.
    var bytes: [8211]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 19 + i / 4096);
    const fd: i32 = @intCast(api.open(src, posix.O_CREAT | posix.O_EXCL | posix.O_WRONLY, 0o644));
    assert(fd >= 0 and api.write(fd, &bytes) == bytes.len and api.close(fd) == 0, "suite37: binary source");
    if (first) tool(&.{ bb, "cp", src, disk }, 0, "");
    tool(&.{ bb, "ls", "-1", "/data" }, 0, "linux.bin");
    tool(&.{ "/bin/cmp", src, disk }, 0, "");
    tool(&.{ bb, "cp", disk, copy }, 0, "");
    tool(&.{ "/bin/cmp", src, copy }, 0, "");
    tool(&.{ bb, "cp", motd, copy }, 0, "");
    tool(&.{ "/bin/cmp", copy, "/etc/motd" }, 0, "");
    assert(api.unlink(src, 0) == 0 and api.unlink(copy, 0) == 0 and api.unlink(motd, 0) == 0 and api.unlink(dir, posix.AT_REMOVEDIR) == 0, "suite37: temporary directory cleanup");
    if (!first) assert(api.unlink(disk, 0) == 0, "suite37: disk cleanup");
    cater.io.writeAll(1, if (first) passed(37) ++ "BusyBox saved (8211 bytes)\n" else passed(37) ++ "BusyBox restored and cleaned (8211 bytes)\n");
}

fn suite38Shell() void {
    const bb = "/bin/busybox";
    const command = "/bin/echo 'shell pipe' | /bin/cat | /bin/busybox cat > /tmp/sh-out; " ++
        "echo appended >> /tmp/sh-out; /bin/cat < /tmp/sh-out; " ++
        "(exit 23); echo status=$?; exit 7";
    captureTool(&.{ bb, "sh", "-c", command }, null, 7, "shell pipe\nappended\nstatus=23\n", true);
    assert(cater.posix.unlink("/tmp/sh-out", 0) == 0, "suite38: redirection cleanup");
    captureTool(&.{ bb, "sh", "-c", "trap 'echo caught' USR1; kill -USR1 $$; echo resumed" }, null, 0, "caught\nresumed\n", true);
    captureTool(&.{ bb, "sh", "-c", "read name; echo \"hello $name\"; (exit 12) & wait $!; echo child=$?" }, "Cater\n", 0, "hello Cater\nchild=12\n", true);
    captureTool(&.{ bb, "sh", "-c", "echo $(/bin/echo hi); /no-such-command 2>/dev/null; echo missing=$?" }, null, 0, "hi\nmissing=127\n", true);
    cater.io.writeAll(1, passed(38) ++ "BusyBox shell, traps, pipes, redirection and status\n");
}

fn suite39Signals() void {
    captureTool(&.{ "/bin/musl-test", "--signals" }, null, 0, "musl signals passed\n", true);
    const neg = posix.negErrno;
    const api = cater.posix;
    const ignore = posix.SigAction{ .handler = posix.SIG_IGN };
    assert(api.sigaction(posix.SIGKILL, &ignore, null) == neg(.EINVAL), "suite39: SIGKILL");
    assert(api.sigaction(posix.SIGSTOP, &ignore, null) == neg(.EINVAL), "suite39: SIGSTOP");
    assert(api.syscall4(posix.Sys.rt_sigaction, posix.SIGUSR1, @intFromPtr(&ignore), 1, 8) == neg(.EFAULT), "suite39: action usercopy");
    var action: posix.SigAction = undefined;
    assert(api.sigaction(posix.SIGUSR1, null, &action) == 0 and action.handler == posix.SIG_DFL, "suite39: disposition changed after fault");
    assert(api.kill(999999, 0) == neg(.ESRCH) and api.kill(1, 65) == neg(.EINVAL), "suite39: pid checks");
    const child = api.fork();
    assert(child >= 0, "suite39: child");
    if (child == 0) {
        _ = api.syscall0(posix.Sys.rt_sigreturn);
        api.exitGroup(77);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == posix.SIGSEGV, "suite39: malformed signal frame");
    cater.io.writeAll(1, passed(39) ++ "Linux signals and invalid return containment\n");
}

fn suite40Entropy() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    var buf: [1234]u8 = undefined;
    assert(api.syscall3(posix.Sys.getrandom, 0, 0, 0) == 0, "suite40: zero count");
    assert(api.getrandom(&buf, 8) == neg(.EINVAL), "suite40: unknown flag");
    assert(api.getrandom(&buf, posix.GRND_RANDOM | posix.GRND_INSECURE) == neg(.EINVAL), "suite40: incompatible flags");
    const first = api.getrandom(&buf, 0);
    if (first == neg(.ENODEV)) {
        assert(api.getrandom(&buf, posix.GRND_INSECURE | posix.GRND_NONBLOCK) == neg(.ENODEV), "suite40: no fallback");
        assert(api.open("/dev/random", posix.O_RDONLY, 0) == neg(.ENOENT), "suite40: missing random");
        assert(api.open("/dev/urandom", posix.O_RDONLY, 0) == neg(.ENOENT), "suite40: missing urandom");
        captureTool(&.{ "/bin/musl-test", "--entropy" }, null, 0, "musl entropy unavailable\n", true);
        cater.io.writeAll(1, passed(40) ++ "Entropy unavailable, no device nodes or AT_RANDOM\n");
        return;
    }
    assert(first > 0 and first < buf.len, "suite40: large short read");
    assert(api.getrandom(buf[0..256], posix.GRND_INSECURE) == 256, "suite40: complete small read");
    const limited = api.getrandom(&buf, posix.GRND_RANDOM);
    assert(limited > 0 and limited <= 512, "suite40: random limit");
    const attempted = api.getrandom(&buf, posix.GRND_NONBLOCK);
    assert(attempted == neg(.EAGAIN) or (attempted > 0 and attempted < buf.len), "suite40: nonblocking");
    assert(api.syscall3(posix.Sys.getrandom, @intFromPtr(ro_sentinel.ptr), 2, 0) == neg(.EFAULT), "suite40: read-only");
    assert(api.syscall3(posix.Sys.getrandom, std.math.maxInt(u64), 2, 0) == neg(.EFAULT), "suite40: overflow");
    assert(api.syscall3(posix.Sys.getrandom, 0, 1, 0) == neg(.EFAULT), "suite40: null address");
    const pages = api.mmap(0, 8192, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_PRIVATE | posix.MAP_ANONYMOUS, -1, 0);
    assert(pages > 0, "suite40: mapping");
    const base: u64 = @intCast(pages);
    assert(api.syscall3(posix.Sys.getrandom, base + 4095, 16, 0) == 16, "suite40: cross-page copy");
    assert(api.munmap(base + 4096, 4096) == 0, "suite40: unmap guard");
    assert(api.syscall3(posix.Sys.getrandom, base + 4095, 16, 0) == neg(.EFAULT), "suite40: unmapped tail");
    assert(api.munmap(base, 4096) == 0, "suite40: unmap destination");

    assert(api.open("/dev/random", posix.O_RDWR, 0) == neg(.EACCES), "suite40: read-only node");
    const fd: i32 = @intCast(api.open("/dev/random", posix.O_NONBLOCK, 0));
    const other: i32 = @intCast(api.open("/dev/random", posix.O_RDONLY, 0));
    const urandom: i32 = @intCast(api.open("/dev/urandom", posix.O_RDONLY, 0));
    const alias: i32 = @intCast(api.dup(fd));
    assert(fd >= 0 and other >= 0 and urandom >= 0 and alias >= 0, "suite40: open devices");
    assert(api.fcntl(alias, posix.F_GETFL, 0) == posix.O_NONBLOCK and api.fcntl(other, posix.F_GETFL, 0) == 0, "suite40: independent opens");
    var events = [_]posix.PollFd{.{ .fd = fd, .events = posix.POLLIN | posix.POLLOUT }};
    assert(api.poll(&events, 3000) == 1 and events[0].revents == posix.POLLIN, "suite40: entropy poll");
    assert(api.read(fd, &buf) > 0, "suite40: nonblocking read");
    assert(api.fcntl(alias, posix.F_SETFL, 0) == 0 and api.fcntl(fd, posix.F_GETFL, 0) == 0, "suite40: alias mode");
    assert(api.read(urandom, &buf) > 0 and api.read(alias, &buf) > 0, "suite40: device reads");
    var children: [4]i32 = undefined;
    for (&children) |*id| {
        id.* = @intCast(api.fork());
        assert(id.* >= 0, "suite40: consumer fork");
        if (id.* == 0) {
            for (0..8) |_| {
                if (api.getrandom(buf[0..256], 0) != 256 or api.read(urandom, buf[0..16]) <= 0) api.exitGroup(1);
            }
            api.exitGroup(0);
        }
    }
    for (children) |child| {
        var status: i32 = -1;
        assert(api.wait4(child, &status, 0) == child and status == 0, "suite40: concurrent refills");
    }
    for ([_]i32{ fd, alias, other, urandom }) |descriptor| assert(api.close(descriptor) == 0, "suite40: close");
    captureTool(&.{ "/bin/musl-test", "--entropy" }, null, 0, "musl entropy passed\n", true);
    cater.io.writeAll(1, passed(40) ++ "VirtIO entropy, getrandom, device reads and AT_RANDOM\n");
}

fn suite41Linking() void {
    const dynamic = "/bin/dynamic-test";
    const busybox = "/usr/bin/busybox";
    captureTool(&.{dynamic}, null, 0, "musl dynamic linking passed\n", true);
    tool(&.{ cater.abi.interpreter, "--list", dynamic }, 0, "libcounter.so => /lib/libcounter.so");
    captureTool(&.{ busybox, "echo", "hello", "Cater" }, null, 0, "hello Cater\n", true);
    captureTool(&.{ busybox, "sh", "-c", "read word; echo \"$word\" | /bin/cat; /bin/dynamic-test" }, "Alpine\n", 0, "Alpine\nmusl dynamic linking passed\n", true);
    captureTool(&.{ busybox, "cat", "/etc/motd" }, null, 0, greeting, true);
    cater.io.writeAll(1, passed(41) ++ "Dynamic musl, startup DSO, dlopen, TLS, RELRO and Alpine BusyBox\n");
}

fn expectFault(address: u64, write: bool, expected: u32) void {
    const api = cater.posix;
    const child = api.fork();
    assert(child >= 0, "suite42: fault fork");
    if (child == 0) {
        const byte: *volatile u8 = @ptrFromInt(address);
        if (write) byte.* = 0xab else _ = byte.*;
        api.exitGroup(77);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == expected, "suite42: fault isolation");
}

fn suite42Protection() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const page = 4096;
    const ro = posix.PROT_READ;
    const rw = ro | posix.PROT_WRITE;
    const anon = posix.MAP_PRIVATE | posix.MAP_ANONYMOUS;
    const file: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    var buf: [5]u8 = undefined;
    assert(file >= 0 and api.lseek(file, 4, posix.SEEK_SET) == 4, "suite42: open motd");
    assert(api.pread(file, &buf, 11) == 5 and mem.eql(u8, &buf, "Cater"), "suite42: positional read");
    assert(api.pread(file, &buf, greeting.len) == 0 and api.pread(file, &buf, std.math.maxInt(u64)) == neg(.EINVAL), "suite42: offsets");
    assert(api.pread(0, &buf, 0) == neg(.ESPIPE), "suite42: console seek");
    assert(api.syscall4(posix.Sys.pread64, @intCast(file), 0, 4, 0) == neg(.EFAULT), "suite42: pread pointer");
    const rc = api.mmap(0, 4 * page, rw, anon, -1, 0);
    assert(rc > 0, "suite42: map region");
    const base: u64 = @intCast(rc);
    const bytes: [*]volatile u8 = @ptrFromInt(base);
    bytes[0] = 11;
    bytes[3 * page] = 33;
    const middle = base + page;
    assert(api.mmap(middle, 2 * page, ro, posix.MAP_PRIVATE | posix.MAP_FIXED, file, 0) == middle, "suite42: fixed snapshot");
    assert(api.lseek(file, 0, posix.SEEK_CUR) == 4 and api.close(file) == 0, "suite42: preserved position");
    assert(bytes[0] == 11 and bytes[page] == 'W' and bytes[page + greeting.len] == 0 and bytes[3 * page] == 33, "suite42: edges and EOF");
    var resident: [4]u8 = undefined;
    assert(api.mincore(base, 4 * page, &resident) == 0 and mem.eql(u8, &resident, &.{ 1, 1, 0, 1 }), "suite42: unbacked suffix");
    expectFault(middle, true, posix.SIGSEGV);
    expectFault(middle + page, false, posix.SIGBUS);
    const child = api.fork();
    assert(child >= 0, "suite42: fork snapshot");
    if (child == 0) {
        if (api.mprotect(middle, 1, rw) != 0) api.exitGroup(1);
        bytes[page] = 'X';
        api.exitGroup(if (bytes[page] == 'X') 0 else 2);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(child), &status, 0) == child and status == 0 and bytes[page] == 'W', "suite42: writable CoW");
    assert(api.mmap(middle + page, page, rw, anon | posix.MAP_FIXED, -1, 0) == middle + page, "suite42: replace suffix");
    bytes[2 * page] = 22;
    assert(api.mprotect(middle, 2 * page, posix.PROT_NONE) == 0, "suite42: hide range");
    expectFault(middle, false, posix.SIGSEGV);
    assert(api.writeRaw(1, middle, 1) == neg(.EFAULT), "suite42: no usercopy");
    assert(api.mprotect(middle, 2 * page, rw) == 0 and bytes[page] == 'W' and bytes[2 * page] == 22, "suite42: restore data");
    assert(api.mprotect(base, page, rw | posix.PROT_EXEC) == neg(.EACCES), "suite42: W^X");
    assert(api.mprotect(base + 1, 1, ro) == neg(.EINVAL) and api.mprotect(base, 1, 8) == neg(.EINVAL), "suite42: invalid protection");
    assert(api.munmap(middle + page, page) == 0 and api.mprotect(base, 4 * page, ro) == neg(.ENOMEM), "suite42: gap");
    bytes[page] = 'Z';
    assert(bytes[0] == 11 and bytes[page] == 'Z' and bytes[3 * page] == 33, "suite42: failed change was atomic");
    assert(api.munmap(base, 4 * page) == 0, "suite42: release region");

    const hidden = api.mmap(0, 3 * page, posix.PROT_NONE, anon, -1, 0);
    assert(hidden > 0, "suite42: reserved guard range");
    const guard: u64 = @intCast(hidden);
    assert(api.mprotect(guard + page, page, rw) == 0, "suite42: activate middle page");
    const center: *volatile u8 = @ptrFromInt(guard + page);
    center.* = 12;
    expectFault(guard, false, posix.SIGSEGV);
    expectFault(guard + 2 * page, true, posix.SIGSEGV);
    assert(center.* == 12 and api.munmap(guard, 3 * page) == 0, "suite42: release guards");

    const heap = api.brk(0);
    assert(api.brk(heap + 2 * page) == heap + 2 * page and api.mprotect(heap + page, 1, ro) == 0, "suite42: split heap");
    assert(api.brk(heap + 3 * page) == heap + 3 * page, "suite42: grow split heap");
    const tail: *volatile u8 = @ptrFromInt(heap + 2 * page);
    tail.* = 17;
    expectFault(heap + page, true, posix.SIGSEGV);
    assert(tail.* == 17 and api.brk(heap) == heap and api.mincore(heap, page, &resident) == neg(.ENOMEM), "suite42: shrink heap");
    cater.io.writeAll(1, passed(42) ++ "Private mappings, fixed replacement, permissions, pread and CoW\n");
}
