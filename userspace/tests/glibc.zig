//! Userspace Linux ABI checks. PID 1 runs installed GNU programs, then
//! waits for each child before checking the next pair of process TIDs.

const harness = @import("command.zig");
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

fn checkVector() void {
    const F = p.FutexWait;
    const mono = p.CLOCK_MONOTONIC;
    var word: u32 = 0;
    const item = F{ .address = @intFromPtr(&word), .value = 0, .flags = F.word_size | p.Futex.private };
    var list: [F.limit + 1]F = @splat(item);
    assert(api.futexWaitVector(list[0..0], null, mono) == p.negErrno(.EINVAL), "waitv: empty");
    assert(api.futexWaitVector(&list, null, mono) == p.negErrno(.EINVAL), "waitv: oversized");
    assert(api.syscall6(p.Sys.futex_waitv, 1, 1, 0, 0, mono, 0) == p.negErrno(.EFAULT), "waitv: array");
    assert(api.syscall6(p.Sys.futex_waitv, @intFromPtr(&list), 1, 1, 0, mono, 0) == p.negErrno(.EINVAL), "waitv: flags");
    assert(api.futexWaitVector(list[0..1], &.{}, 99) == p.negErrno(.EINVAL), "waitv: clock");
    assert(api.futexWaitVector(list[0..1], &.{ .tv_nsec = 1_000_000_000 }, mono) == p.negErrno(.EINVAL), "waitv: timespec");
    const last = &list[F.limit - 1];
    const full = list[0..F.limit];
    last.reserved = 1;
    assert(api.futexWaitVector(full, &.{}, mono) == p.negErrno(.EINVAL), "waitv: reserved");
    last.* = item;
    last.flags = p.Futex.private;
    assert(api.futexWaitVector(full, &.{}, mono) == p.negErrno(.EINVAL), "waitv: missing word size");
    last.* = item;
    last.value = 1;
    assert(api.futexWaitVector(full, &.{}, mono) == p.negErrno(.EAGAIN), "waitv: last comparison");
    assert(api.futexWake(&word, F.limit) == 0, "waitv: mismatched prefix cleanup");
    last.* = item;
    last.address = 0;
    assert(api.futexWaitVector(full, &.{}, mono) == p.negErrno(.EFAULT), "waitv: last page");
    assert(api.futexWake(&word, F.limit) == 0, "waitv: faulted prefix cleanup");
    last.* = item;
    for ([_]u32{ mono, p.CLOCK_REALTIME }) |clock| {
        assert(api.futexWaitVector(full, &.{}, clock) == p.negErrno(.ETIMEDOUT), "waitv: full vector expiration");
        assert(api.futexWake(&word, F.limit) == 0, "waitv: timed out prefix cleanup");
    }
}

/// Check the dynamic runtime, independent applications and Linux thread primitives.
pub fn run() void {
    harness.captureTool(&.{"/bin/glibc-test"}, null, 0, "glibc 2.41 startup passed\n", true);
    cater.io.writeAll(1, passed(273) ++ "GNU loader, auxiliary vector, initial TLS and heap\n");
    harness.captureTool(&.{ "/bin/getconf", "GNU_LIBC_VERSION" }, null, 0, "glibc 2.41\n", true);
    harness.captureTool(&.{ "/usr/gnu/busybox", "sh", "-c", "printf 'one\\ntwo\\n' | /usr/gnu/busybox wc -l" }, null, 0, "2\n", true);
    cater.io.writeAll(1, passed(274) ++ "GNU getconf and glibc BusyBox pipeline\n");
    harness.captureTool(&.{ "/bin/glibc-test", "--threads" }, null, 0, "glibc threads passed\n", true);
    cater.io.writeAll(1, passed(275) ++ "GNU pthreads, TLS, conditions, barrier, robust mutex and join\n");
    harness.captureTool(&.{ "/bin/glibc-test", "--processes" }, null, 0, "glibc processes passed\n", true);
    cater.io.writeAll(1, passed(276) ++ "GNU fork, posix_spawn, missing executable and wait\n");
    checkClone();
    cater.io.writeAll(1, passed(277) ++ "Clone3 version handling, copy faults and independent TID stores\n");
    checkUpdate();
    cater.io.writeAll(1, passed(278) ++ "Futex wake operation, aliasing, shifts, masks and errors\n");
    checkVector();
    harness.captureTool(&.{ "/bin/glibc-test", "--waitv" }, null, 0, "glibc vector waits passed\n", true);
    cater.io.writeAll(1, passed(279) ++ "Futex vectors, requeue, signal interruption, shared keys and rollback\n");
}
