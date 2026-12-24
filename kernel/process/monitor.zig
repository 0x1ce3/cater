//! Layer 3 system observations shared by procfs and both syscall ABIs.
//! Copy values under independent locks. Do not cross a lock boundary with
//! borrowed process, run queue or frame database pointers.

const stats = @import("cater_abi").native.monitor;
const slab = @import("../memory/slab.zig");
const fatfs = @import("../fs/fat/vfs.zig");
const frame = @import("../memory/frame.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const proc = @import("process.zig");
const p = @import("cater_abi").posix;

/// Fill the whole-machine totals and any requested prefix of the CPU list.
pub fn sample(out: *stats.System, cpus: []stats.Cpu) usize {
    const memory = frame.globalStats();
    const ids = proc.population();
    out.* = .{
        .total_bytes = memory.managed_usable_frames * frame.page_size,
        .free_bytes = memory.free_frames * frame.page_size,
        .slab_bytes = slab.activeSlabPages() * frame.page_size,
        .cached_bytes = fatfs.cachedBytes(),
        .processes = ids.count,
        .last_tid = ids.last_tid,
    };
    return scheduler.counters(out, cpus);
}

/// Linux clients subtract process start ticks from uptime. Round up to
/// avoid an underflow for a process that began within the last second.
pub fn linuxInfo() p.SysInfo {
    var value: stats.System = undefined;
    _ = sample(&value, &.{});
    return .{
        .uptime = @intCast((value.uptime_us +| 999_999) / 1_000_000),
        .loads = value.loads,
        .totalram = value.total_bytes,
        .freeram = value.free_bytes,
        .procs = @intCast(@min(value.tasks, 0xffff)),
    };
}
