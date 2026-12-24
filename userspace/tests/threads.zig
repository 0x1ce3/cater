//! User layer thread integration tests. All worker arguments and completion
//! words live in the owning process until join or deliberate group exit.

const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;
const support = @import("support.zig");
const assert = support.assert;
const passed = support.passed;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, option }, null, 0, expected, true);
}

/// Check both Linux runtimes and the freestanding SDK on every boot.
pub fn run() void {
    both("--threads", "musl pthreads passed threads=6 cpus=4 increments=576\n");
    cater.io.writeAll(1, passed(43) ++ "Linux pthreads, four CPUs, TLS, mutexes, conditions, barriers and destructors\n");
    both("--futex", "musl futex passed\n");
    cater.io.writeAll(1, passed(44) ++ "Linux futex waits, bitsets, requeue, shared wake, robust lists and signals\n");
    both("--lifecycle", "musl lifecycle passed\n");
    both("--thread-mappings", "musl concurrent mappings passed\n");
    cater.io.writeAll(1, passed(45) ++ "Linux thread groups, fork, exec, exit, CoW, remote permissions and shared faults\n");
    sdk();
    cater.io.writeAll(1, passed(46) ++ "Cater threads, guarded stacks, repeated joins and channel cancellation\n");
}

const Channel = struct {
    pair: [2]u32 = undefined,
    ready: u32 = 0,
};

fn reader(arg: usize) usize {
    const channel: *Channel = @ptrFromInt(arg);
    var payload: [4]u8 = undefined;
    var bytes: usize = 0;
    var handles: usize = 0;
    @atomicStore(u32, &channel.ready, 1, .release);
    _ = api.futexWake(&channel.ready, 1);
    const rc = cater.native.channelRecv(channel.pair[1], &payload, &.{}, 0, &bytes, &handles);
    if (rc < 0 or bytes != 4 or handles != 0 or !std.mem.eql(u8, &payload, "ping")) return 1;
    return 0;
}

fn startReader(worker: *cater.Thread, channel: *Channel) void {
    assert(cater.native.channelCreate(&channel.pair) == 0, "suite46: channel");
    worker.start(reader, @intFromPtr(channel)) catch return assert(false, "suite46: start reader");
    while (@atomicLoad(u32, &channel.ready, .acquire) == 0) {
        const rc = api.futexWait(&channel.ready, 0, &.{ .tv_sec = 2 });
        assert(rc == 0 or rc == abi.negErrno(.EAGAIN), "suite46: reader ready");
    }
}

fn echo(arg: usize) usize {
    return arg ^ 0xca7e;
}

fn sdk() void {
    const neg = abi.negErrno;
    harness.tool(&.{ "/bin/threads", "16" }, 0, "Joined 16 workers on 4 CPUs\n");
    harness.tool(&.{ "/bin/threads", "0" }, 2, "Usage: threads [1-16]");
    var worker = cater.Thread{};
    assert(worker.join() == error.NotStarted, "suite46: join before start");
    var stack: [256]u8 align(16) = undefined;
    const sp = @intFromPtr(&stack) + stack.len;
    const flags = abi.Clone.thread | abi.Clone.parent_settid;
    assert(api.syscall6(abi.Sys.clone, 0x100, sp, 0, 0, 0, 0) == neg(.EINVAL), "suite46: incomplete sharing");
    assert(api.syscall6(abi.Sys.clone, flags, sp - 1, 0, 0, 0, 0) == neg(.EINVAL), "suite46: stack alignment");
    assert(api.syscall6(abi.Sys.clone, flags, sp, 0, 0, 0, 0) == neg(.EFAULT), "suite46: TID fault");
    var channel = Channel{};
    startReader(&worker, &channel);
    assert(worker.start(echo, 1) == error.Busy, "suite46: start twice");
    assert(cater.native.channelSend(channel.pair[0], "ping", &.{}) >= 0, "suite46: send to sibling");
    assert((worker.join() catch 1) == 0, "suite46: receive on shared handle");
    for (channel.pair) |handle| assert(cater.native.handleClose(handle) == 0, "suite46: close channel");
    var previous: u64 = 0;
    for (0..72) |i| {
        worker.start(echo, i) catch return assert(false, "suite46: recycle stack");
        if (i != 0) assert(worker.base == previous, "suite46: reuse released stack range");
        previous = worker.base;
        assert((worker.join() catch 0) == (i ^ 0xca7e), "suite46: returned value");
    }
    // A task blocked on a native handle must leave with its Linux siblings.
    const pid = api.fork();
    assert(pid >= 0, "suite46: fork group");
    if (pid == 0) {
        var blocked = Channel{};
        startReader(&worker, &blocked);
        _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
        api.exitGroup(29);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 29 << 8, "suite46: interrupt channel");
}
