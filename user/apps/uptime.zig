//! Userspace uptime display. One local sample supplies the complete row
//! without assuming a wall-clock epoch or reading any process memory.

const std = @import("std");
const cater = @import("cater");
const out = @import("monitor_output.zig");

const usage = "usage: uptime [-p]\nShow uptime, process and task counts, and 1, 5 and 15 minute loads.\n";

/// Print one report. Pretty mode emits only elapsed time.
pub fn main(argv: []const [:0]const u8) u8 {
    const pretty = argv.len == 2 and std.mem.eql(u8, argv[1], "-p");
    if (argv.len != 1 and !pretty) {
        const help = argv.len == 2 and std.mem.eql(u8, argv[1], "--help");
        cater.io.writeAll(if (help) 1 else 2, usage);
        return if (help) 0 else 2;
    }
    const system = cater.monitor.totals() catch |err| return out.failed("uptime", err);
    out.uptime(&system, pretty) catch |err| return out.failed("uptime", err);
    return 0;
}
