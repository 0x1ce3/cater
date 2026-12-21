//! Userspace monitor output. All formatting uses short, bounded rows and
//! propagates write failures so a broken pipeline stops sampling.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const stats = cater.abi.native.monitor;
const p = cater.abi.posix;
const args = @import("monitor_args.zig");

/// Format one bounded row and complete any short writes.
pub fn print(comptime fmt: []const u8, values: anytype) !void {
    var buf: [384]u8 = undefined;
    try cater.io.writeFully(1, try std.fmt.bufPrint(&buf, fmt, values));
}

/// Show elapsed time without assuming the machine has a real-time clock.
pub fn uptime(sys: *const stats.System, pretty: bool) !void {
    const sec = sys.uptime_us / 1_000_000;
    const days = sec / 86400;
    try print("up ", .{});
    if (days != 0) try print("{d} day{s}, ", .{ days, if (days == 1) "" else "s" });
    const h = sec / 3600 % 24;
    const m = sec / 60 % 60;
    const s = sec % 60;
    if (pretty) return print("{d}h {d}m {d}s\n", .{ h, m, s });
    try print("{d:0>2}:{d:0>2}:{d:0>2}  {d} processes  {d}/{d} runnable  load ", .{
        h, m, s, sys.processes, sys.cpu.runnable, sys.tasks,
    });
    for (sys.loads, 0..) |load, i| {
        const value = (load * 100 + stats.load_scale / 2) / stats.load_scale;
        try print("{d}.{d:0>2}{s}", .{ value / 100, value % 100, if (i == 2) "\n" else " " });
    }
}

/// Print CPU time percentages relative to the total for this interval.
pub fn cpuLine(cpu: stats.Cpu, aggregate: bool) !void {
    var label: [12]u8 = undefined;
    const name = if (aggregate) "CPU" else try std.fmt.bufPrint(&label, "CPU{d}", .{cpu.id});
    const user, const nice, const system, const idle = args.shares(.{ cpu.user_us, cpu.nice_us, cpu.system_us, cpu.idle_us }, 1000);
    try print("{s:<5} {d:>3}.{d}% user {d:>3}.{d}% nice {d:>3}.{d}% system {d:>3}.{d}% idle\n", .{
        name, user / 10, user % 10, nice / 10, nice % 10, system / 10, system % 10, idle / 10, idle % 10,
    });
}

/// Wait at least one interval without busy looping.
pub fn pause(ms: u32) !void {
    const ts = p.Timespec{ .tv_sec = ms / 1000, .tv_nsec = (ms % 1000) * 1_000_000 };
    if (api.nanosleep(&ts) != 0) return error.SleepFailed;
}

/// Map a parsing or runtime failure to a command exit status.
pub fn failed(tool: []const u8, err: anyerror) u8 {
    cater.io.eprint("{s}: {s}\n", .{ tool, @errorName(err) });
    return 1;
}
