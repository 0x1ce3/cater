//! Userspace interval statistics. Read two complete system snapshots and
//! divide by elapsed monotonic time, including any scheduling delay.

const std = @import("std");
const cater = @import("cater");
const out = @import("monitor_output.zig");
const args = @import("monitor_args.zig");
const decimal = @import("decimal.zig").decimal;

const usage = "usage: vmstat [delay [count]]\n" ++
    "Show memory, task and CPU statistics. Delay accepts seconds or ms. Defaults to one report since boot.\n";

fn report(delay: u32, count: u32) !void {
    var previous: cater.abi.native.monitor.System = .{};
    try out.print("  run tasks  free KiB cache KiB   irq/s   ctx/s  us  ni  sy  id\n", .{});
    for (0..count) |i| {
        if (i != 0) try out.pause(delay);
        const sys = try cater.monitor.totals();
        const delta = sys.cpu.delta(previous.cpu);
        const shares = args.shares(.{ delta.user_us, delta.nice_us, delta.system_us, delta.idle_us }, 100);
        const elapsed = sys.uptime_us -| previous.uptime_us;
        const intr = delta.ticks +| delta.ipis +| delta.external;
        try out.print("{d:>5} {d:>5} {d:>9} {d:>9} {d:>7} {d:>7} {d:>3} {d:>3} {d:>3} {d:>3}\n", .{
            sys.cpu.runnable,              sys.tasks,                               sys.free_bytes / 1024, sys.cached_bytes / 1024,
            args.perSecond(intr, elapsed), args.perSecond(delta.switches, elapsed), shares[0],             shares[1],
            shares[2],                     shares[3],
        });
        previous = sys;
    }
}

fn invalid() u8 {
    cater.io.writeAll(2, usage);
    return 2;
}

/// Repeat when a delay is supplied. An explicit count includes the boot row.
pub fn main(argv: []const [:0]const u8) u8 {
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    if (argv.len > 3) return invalid();
    const delay = if (argv.len >= 2) args.interval(argv[1]) catch return invalid() else 0;
    const count: u64 = if (argv.len == 1) 1 else if (argv.len == 2) std.math.maxInt(u32) else decimal(argv[2]) catch return invalid();
    if (count == 0 or count > std.math.maxInt(u32)) return invalid();
    report(delay, @intCast(count)) catch |err| return out.failed("vmstat", err);
    return 0;
}
