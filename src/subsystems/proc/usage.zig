//! Layer 3 process resource accounting. Membership and retired totals
//! are stable under the lifecycle lock. Each live thread is sampled under
//! just its own run queue lock. The address-space peak is atomic.

const std = @import("std");
const native = @import("../../abi/native.zig");
const p = @import("../../abi/posix.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const Counters = @import("../../ke/sched/runtime.zig").Counters;
const proc = @import("process.zig");
const Process = proc.Process;

fn toLong(n: u64) i64 {
    return @intCast(@min(n, std.math.maxInt(i64)));
}

/// Disjoint execution totals and the highest resident set of any one image.
pub const Usage = struct {
    cpu: Counters = .{},
    peak_kib: u64 = 0,

    /// Child usage includes its own collected descendants. A peak is not
    /// additive, even for multiple children running at the same time.
    pub fn add(self: *Usage, other: Usage) void {
        self.cpu.add(other.cpu);
        self.peak_kib = @max(self.peak_kib, other.peak_kib);
    }

    /// Marshal only measured fields. All other counters default to zero.
    pub fn record(self: Usage) p.Rusage {
        return .{
            .ru_utime = .fromMicros(self.cpu.user_us),
            .ru_stime = .fromMicros(self.cpu.system_us),
            .ru_maxrss = toLong(self.peak_kib),
            .ru_minflt = toLong(self.cpu.minor_faults),
            .ru_majflt = toLong(self.cpu.major_faults),
            .ru_nvcsw = toLong(self.cpu.voluntary),
            .ru_nivcsw = toLong(self.cpu.involuntary),
        };
    }
};

/// Pin one image while looking up the PID. Drop the lifecycle lock
/// before the lower-ranked VM lock and before a possible final release.
pub fn memory(caller: *Process, pid: u32) error{NoProcess}!native.ProcessMemory {
    var peak: u64 = 0;
    const image = blk: {
        const lock = proc.lifecycleLock();
        const guard = lock.lock();
        defer lock.unlock(guard);
        const target = if (pid == 0) caller else proc.findLocked(pid) orelse return error.NoProcess;
        peak = target.retired_usage.peak_kib * 1024;
        if (target.state == .zombie) return .{ .peak_resident = peak };
        break :blk target.image.retainRoot();
    };
    defer image.release();
    return imageMemory(image, peak);
}

/// Sample a pinned address space outside the process lifecycle lock.
/// The caller supplies the peak across any retired images in bytes.
pub fn imageMemory(image: *const @import("image.zig").Image, peak: u64) native.ProcessMemory {
    const sample = image.space.memory();
    return .{
        .mapped = sample.usage.mapped,
        .resident = sample.resident,
        .data = sample.usage.data,
        .stack = sample.usage.stack,
        .peak_resident = @max(peak, sample.peak),
    };
}

/// The last task is outside the live list during final file writeback.
/// Until the zombie is published its final interval still advances.
pub fn ownLocked(owner: *Process) Usage {
    var result = owner.retired_usage;
    if (owner.state != .running) return result;
    result.peak_kib = @max(result.peak_kib, owner.image.space.peakResidentKiB());
    var it = owner.tasks.first;
    while (it) |node| : (it = node.next)
        result.cpu.add(scheduler.usage(proc.Task.fromNode(node).thread));
    if (owner.last_task) |task| result.cpu.add(scheduler.usage(task.thread));
    return result;
}

/// A wait result covers both this child and the descendants it reaped.
pub fn treeLocked(owner: *Process) Usage {
    var result = ownLocked(owner);
    result.add(owner.child_usage);
    return result;
}

/// Sample resources at one membership snapshot, before any user copy.
pub fn get(owner: *Process, which: i32) error{InvalidArgument}!Usage {
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    return switch (which) {
        p.RUSAGE_SELF => ownLocked(owner),
        p.RUSAGE_CHILDREN => owner.child_usage,
        p.RUSAGE_THREAD => .{
            .cpu = scheduler.usage(proc.currentTask().thread),
            .peak_kib = @max(owner.retired_usage.peak_kib, owner.image.space.peakResidentKiB()),
        },
        else => error.InvalidArgument,
    };
}

/// Snapshot process and collected child ticks under one lock.
pub fn times(owner: *Process) p.Tms {
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    const current = ownLocked(owner).cpu;
    const children = owner.child_usage.cpu;
    return .{
        .tms_utime = p.usage.ticks(current.user_us),
        .tms_stime = p.usage.ticks(current.system_us),
        .tms_cutime = p.usage.ticks(children.user_us),
        .tms_cstime = p.usage.ticks(children.system_us),
    };
}

/// Linux process clocks accept another process leader. Per-thread clock
/// identifiers only select threads in the calling process.
pub fn cpuMicros(caller: *Process, clock: p.usage.CpuClock) error{InvalidArgument}!u64 {
    const lock = proc.lifecycleLock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    return cpuMicrosLocked(caller, clock);
}

/// Read a bound clock under a stable process and task membership snapshot.
/// Interrupt code must bind a thread clock to its TID before arming it.
pub fn cpuMicrosLocked(caller: *Process, clock: p.usage.CpuClock) error{InvalidArgument}!u64 {
    const counters = if (clock.thread) blk: {
        const task = if (clock.id == 0) proc.currentTask() else caller.findTaskLocked(clock.id) orelse return error.InvalidArgument;
        break :blk scheduler.usage(task.thread);
    } else blk: {
        const owner = if (clock.id == 0) caller else proc.findLocked(clock.id) orelse return error.InvalidArgument;
        if (owner.state == .detached) return error.InvalidArgument;
        break :blk ownLocked(owner).cpu;
    };
    return if (clock.user_only) counters.user_us else counters.cpuUs();
}

test "child accounting aggregates CPU and faults but retains only the largest peak" {
    var collected = Usage{ .cpu = .{ .user_us = 9_900, .minor_faults = 3 }, .peak_kib = 128 };
    collected.add(.{ .cpu = .{ .user_us = 100, .system_us = 2_000_001, .minor_faults = 4 }, .peak_kib = 92 });
    const record = collected.record();
    try std.testing.expectEqual(128, record.ru_maxrss);
    try std.testing.expectEqual(7, record.ru_minflt);
    try std.testing.expectEqual(1, p.usage.ticks(collected.cpu.user_us));
    try std.testing.expectEqual(2, record.ru_stime.tv_sec);
    try std.testing.expectEqual(1, record.ru_stime.tv_usec);
    try std.testing.expectEqual(0, record.ru_inblock);
    collected.add(.{ .peak_kib = 192 });
    try std.testing.expectEqual(192, collected.record().ru_maxrss);
}
