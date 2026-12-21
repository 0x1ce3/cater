//! Layer 3 process resource limits. Only the process lifecycle lock can
//! change a limit pair. Data paths read the active ceiling atomically so
//! descriptor allocation and filesystem operations take no extra locks.

const std = @import("std");
const footprint = @import("../../mm/footprint.zig");
const p = @import("../../abi/posix.zig");
const proc = @import("process.zig");
const Process = proc.Process;
const infinity = p.RLIM_INFINITY;

/// The hard ceiling and soft value are observed together under the
/// lifecycle lock. A single resource acquisition needs only the soft value.
pub const Setting = struct {
    soft: std.atomic.Value(u64) = .init(infinity),
    hard: u64 = infinity,

    /// Initialize a resource with a fixed implementation capacity.
    pub fn capped(n: u64) Setting {
        return .{ .soft = .init(n), .hard = n };
    }

    /// Sample once at the start of a bounded operation.
    pub fn current(self: *const Setting) u64 {
        return self.soft.load(.acquire);
    }

    /// Sample both values while holding the process lifecycle lock.
    pub fn read(self: *const Setting) p.Rlimit {
        return .{ .rlim_cur = self.current(), .rlim_max = self.hard };
    }

    fn set(self: *Setting, next: p.Rlimit) void {
        self.hard = next.rlim_max;
        self.soft.store(next.rlim_cur, .release);
    }

    fn exchange(self: *Setting, next: ?p.Rlimit) !p.Rlimit {
        const old = self.read();
        if (next) |value| {
            if (value.rlim_cur > value.rlim_max) return error.InvalidArgument;
            if (value.rlim_max > self.hard) return error.RaiseLimit;
            self.set(value);
        }
        return old;
    }
};

/// Resource limits belong to the process, even during vfork.
/// The descriptor ceiling lives on its allocation table.
pub const Limits = struct {
    cpu: Setting = .{},
    fsize: Setting = .{},
    // A process may opt into restoring its initial weight, never a boost.
    nice: Setting = .{ .soft = .init(0), .hard = 20 },
    tasks: Setting = .{},
    pending: Setting = .{},
    mapped: Setting = .{},
    data: Setting = .{},
    stack: Setting = .{ .soft = .init(footprint.default_stack), .hard = footprint.max_stack },

    /// Capture ceilings for one VM operation, including an unpublished exec.
    pub fn memory(self: *const Limits) footprint.Budget {
        return .{ .mapped = self.mapped.current(), .data = self.data.current(), .stack = self.stack.current() };
    }
};

/// Copy the parent's ceilings while publishing a new process. CPU usage
/// starts at zero and the child receives its own next warning threshold.
pub fn inheritLocked(child: *Process, parent: *Process) void {
    child.fd_table.limit.set(parent.fd_table.limit.read());
    inline for (@typeInfo(Limits).@"struct".field_names) |name|
        @field(child.limits, name).set(@field(parent.limits, name).read());
    proc.timers.cpuLimitLocked(child);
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

/// Charge each timer reservation once, even while its signal is pending.
/// Keep reserved records charged until a signal reader actually commits.
pub fn checkPendingLocked(owner: *Process) error{WouldBlock}!void {
    const ceiling = owner.limits.pending.current();
    if (ceiling == infinity) return;
    var count: usize = 0;
    for (proc.tableLocked()) |entry| {
        const member = entry orelse continue;
        if (member.task_count == 0) continue;
        count += member.signals.queue.charged() + member.timers.reservedCount();
        if (count >= ceiling) return error.WouldBlock;
        var cursor = member.tasks.first;
        while (cursor) |node| : (cursor = node.next) {
            count += proc.Task.fromNode(node).signals.queue.charged();
            if (count >= ceiling) return error.WouldBlock;
        }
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
    if (next != null and resource == p.RLIMIT_CPU) proc.timers.cpuLimitLocked(target);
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
