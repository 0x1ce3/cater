//! Userspace Linux ABI checks. PID 1 runs installed GNU programs, then
//! waits for each child before checking the next pair of process TIDs.

const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const tests = @import("support.zig");
const assert = tests.assert;
const passed = tests.passed;

fn checkClone() void {
    var parent: u32 = 0;
    var child: u32 = 0;
    var request: p.CloneArgs = .{
        .flags = p.Clone.parent_settid | p.Clone.child_settid | p.Clone.child_cleartid,
        .exit_signal = p.SIGCHLD,
        .parent_tid = @intFromPtr(&parent),
        .child_tid = @intFromPtr(&child),
    };
    const pid = api.clone3(&request);
    if (pid == 0) api.exitGroup(if (@atomicLoad(u32, &child, .acquire) == api.getpid() and parent == 0) 41 else 42);
    assert(pid > 0 and @atomicLoad(u32, &parent, .acquire) == pid and child == 0, "clone3: parent and child stores");
    var status: i32 = 0;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 41 << 8, "clone3: child PID in private image");
    request.child_tid = 0;
    assert(api.clone3(&request) == p.negErrno(.EFAULT) and parent == pid, "clone3: failed child store");
    request.child_tid = @intFromPtr(&child);
    request.parent_tid = 0;
    assert(api.clone3(&request) == p.negErrno(.EFAULT), "clone3: failed parent store");
    const bad_tls = p.CloneArgs{ .flags = p.Clone.settls, .exit_signal = p.SIGCHLD, .tls = 0xffff_ffff_ffff_ffff };
    assert(api.clone3(&bad_tls) == p.negErrno(.EINVAL), "clone3: invalid user TLS");
    request.stack_size = 16;
    assert(api.clone3(&request) == p.negErrno(.EINVAL), "clone3: inconsistent stack");
    assert(api.syscall2(p.Sys.clone3, 0, 64) == p.negErrno(.EFAULT), "clone3: inaccessible block");
    var extended: [96]u8 align(8) = @splat(0);
    extended[95] = 1;
    assert(api.syscall2(p.Sys.clone3, @intFromPtr(&extended), 96) == p.negErrno(.E2BIG), "clone3: future extension");
    assert(api.syscall2(p.Sys.clone3, @intFromPtr(&extended), 63) == p.negErrno(.EINVAL), "clone3: short block");
    assert(api.syscall2(p.Sys.clone3, @intFromPtr(&extended), 4097) == p.negErrno(.E2BIG), "clone3: oversized block");
}

fn checkUpdate() void {
    var word: u32 = 0;
    var next: u32 = 1;
    for ([_]struct { u32, u32 }{
        .{ 0x1000_2001, 3 }, .{ 0x2000_4000, 7 },   .{ 0x3000_2000, 5 },
        .{ 0x4000_4000, 1 }, .{ 0x000f_f000, 255 }, .{ 0x8001_f000, 0x8000_0000 },
    }) |case| {
        assert(api.futexWakeOp(&word, 1, &next, 1, case[0]) == 0 and @atomicLoad(u32, &next, .acquire) == case[1], "wake op: result");
    }
    assert(api.futexWakeOp(&next, 0, &next, 0, 0x100f_f000) == 0 and @atomicLoad(u32, &next, .acquire) == 0x8000_00ff, "wake op: alias");
    assert(api.futexWakeOp(&word, 1, &next, 1, 0x0700_0000) == p.negErrno(.ENOSYS), "wake op: invalid comparison");
    assert(api.futexWakeOp(&word, 1, &next, 0xffff_ffff, 0) == p.negErrno(.EINVAL), "wake op: negative count");
    assert(@atomicLoad(u32, &next, .acquire) == 0x8000_00ff, "wake op: no write on error");
}

/// Check the dynamic runtime, independent applications and Linux thread primitives.
pub fn run() void {
    tests.captureTool(&.{"/bin/glibc-test"}, null, 0, "glibc 2.41 startup passed\n", true);
    cater.io.writeAll(1, passed(273) ++ "GNU loader, auxiliary vector, initial TLS and heap\n");
    tests.captureTool(&.{ "/bin/getconf", "GNU_LIBC_VERSION" }, null, 0, "glibc 2.41\n", true);
    tests.captureTool(&.{ "/usr/gnu/busybox", "sh", "-c", "printf 'one\\ntwo\\n' | /usr/gnu/busybox wc -l" }, null, 0, "2\n", true);
    cater.io.writeAll(1, passed(274) ++ "GNU getconf and glibc BusyBox pipeline\n");
    tests.captureTool(&.{ "/bin/glibc-test", "--threads" }, null, 0, "glibc threads passed\n", true);
    cater.io.writeAll(1, passed(275) ++ "GNU pthreads, TLS, conditions, barrier, robust mutex and join\n");
    tests.captureTool(&.{ "/bin/glibc-test", "--processes" }, null, 0, "glibc processes passed\n", true);
    cater.io.writeAll(1, passed(276) ++ "GNU fork, posix_spawn, missing executable and wait\n");
    checkClone();
    cater.io.writeAll(1, passed(277) ++ "Clone3 version handling, copy faults and independent TID stores\n");
    checkUpdate();
    cater.io.writeAll(1, passed(278) ++ "Futex wake operation, aliasing, shifts, masks and errors\n");
}
