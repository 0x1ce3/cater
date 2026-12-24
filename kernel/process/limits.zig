//! Layer 3 process resource limits. Only the process lifecycle lock can
//! change a limit pair. Data paths read the active ceiling atomically so
//! descriptor allocation and filesystem operations take no extra locks.

const std = @import("std");
const p = @import("cater_abi").posix;
const proc = @import("table.zig");
const Process = proc.Process;
const infinity = p.RLIM_INFINITY;

const limits = @import("limit_state.zig");
const timers = @import("timers.zig");
/// One soft and hard limit pair.
pub const Setting = limits.Setting;
/// Per-process resource ceilings.
pub const Limits = limits.Limits;

/// Copy the parent's ceilings while publishing a new process. CPU usage
/// starts at zero and the child receives its own next warning threshold.
pub fn inheritLocked(child: *Process, parent: *Process) void {
    child.fd_table.limit.set(parent.fd_table.limit.read());
    inline for (@typeInfo(Limits).@"struct".field_names) |name|
        @field(child.limits, name).set(@field(parent.limits, name).read());
    timers.cpuLimitLocked(child);
}

/// All current processes share one real UID. Include an unreaped leader
/// and any creator that reserved capacity before writing a child TID.
pub fn checkTaskLocked(owner: *Process) error{WouldBlock}!void {
    const ceiling = owner.limits.tasks.current();
    if (ceiling == infinity) return;
    var count: usize = 0;
    for (proc.tableLocked()) |entry| {
        const member = entry orelse continue;
        count += member.task_count + @intFromBool(member.last_task != null);
        count += @intFromBool(member.creating_task);
        if (count >= ceiling) return error.WouldBlock;
    }
}

// Give callers a deterministic value for fixed facilities. Never accept
// a changed ceiling until the corresponding operation enforces it.
fn fixed(resource: u32, next: ?p.Rlimit) !p.Rlimit {
    const size: u64 = switch (resource) {
        p.RLIMIT_CORE, p.RLIMIT_MEMLOCK, p.RLIMIT_LOCKS, p.RLIMIT_MSGQUEUE, p.RLIMIT_RTPRIO => 0,
        p.RLIMIT_RSS, p.RLIMIT_RTTIME => infinity,
        else => return error.InvalidArgument,
    };
    if (next) |value| {
        if (value.rlim_cur > value.rlim_max) return error.InvalidArgument;
        if (value.rlim_max > size) return error.RaiseLimit;
        if (value.rlim_cur != size or value.rlim_max != size) return error.FixedLimit;
    }
    return .{ .rlim_cur = size, .rlim_max = size };
}

/// Resolve the process and exchange both limits without exposing a
/// process pointer beyond its lifecycle guard. Related TIDs share limits.
pub fn exchange(caller: *Process, pid: i32, resource: u32, next: ?p.Rlimit) !p.Rlimit {
    if (pid < 0) return error.NoProcess;
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    const target = if (pid == 0) caller else blk: {
        const id: u32 = @intCast(pid);
        if (proc.findLocked(id)) |found| break :blk found;
        const member = proc.findTaskLocked(id) orelse return error.NoProcess;
        break :blk member.process;
    };
    if (next != null and target != caller and target.ppid != caller.pid) return error.RaiseLimit;
    if (next != null and (target.state != .running or target.task_count == 0)) return error.NoProcess;
    const field = switch (resource) {
        p.RLIMIT_NICE => &target.limits.nice,
        p.RLIMIT_AS => &target.limits.mapped,
        p.RLIMIT_DATA => &target.limits.data,
        p.RLIMIT_STACK => &target.limits.stack,
        p.RLIMIT_CPU => &target.limits.cpu,
        p.RLIMIT_FSIZE => &target.limits.fsize,
        p.RLIMIT_NOFILE => &target.fd_table.limit,
        p.RLIMIT_NPROC => &target.limits.tasks,
        p.RLIMIT_SIGPENDING => &target.limits.pending,
        else => return fixed(resource, next),
    };
    const previous = try field.exchange(next);
    if (next != null and resource == p.RLIMIT_CPU) timers.cpuLimitLocked(target);
    return previous;
}

test "limit exchanges validate before publishing and never restore a lowered ceiling" {
    const t = std.testing;
    var limit = Setting.capped(64);
    const reduced = p.Rlimit{ .rlim_cur = 7, .rlim_max = 30 };
    try t.expectEqual(p.Rlimit{ .rlim_cur = 64, .rlim_max = 64 }, try limit.exchange(reduced));
    try t.expectError(error.RaiseLimit, limit.exchange(.{ .rlim_cur = 8, .rlim_max = 31 }));
    try t.expectError(error.InvalidArgument, limit.exchange(.{ .rlim_cur = 8, .rlim_max = 7 }));
    try t.expectEqual(reduced, try limit.exchange(null));
    try t.expectEqual(reduced, try limit.exchange(.{ .rlim_cur = 30, .rlim_max = 30 }));
    try t.expectEqual(30, limit.current());
    var any = Setting{};
    try t.expectEqual(infinity, any.current());
    try t.expectEqual(infinity, (try any.exchange(.{ .rlim_cur = 0, .rlim_max = 0 })).rlim_max);
    try t.expectError(error.RaiseLimit, any.exchange(.{ .rlim_cur = 1, .rlim_max = 1 }));
}
