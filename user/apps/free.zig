//! Userspace physical memory report. One sample provides each column.
//! Slab and cache pages are included in used memory.

const std = @import("std");
const cater = @import("cater");
const out = @import("monitor_output.zig");

const usage = "usage: free [-b|-k|-m|-h]\nShow memory in bytes, KiB (default), MiB or human-readable units.\n";
const Unit = enum { bytes, kib, mib, human };

fn amount(bytes: u64, unit: Unit, buf: []u8) ![]const u8 {
    if (unit == .human) {
        const names = [_][]const u8{ "B", "K", "M", "G", "T", "P", "E" };
        var scale: u64 = 1;
        var i: usize = 0;
        while (bytes / scale >= 1024) : (i += 1) scale *= 1024;
        if (i == 0) return std.fmt.bufPrint(buf, "{d}B", .{bytes});
        const tenths: u64 = @intCast((@as(u128, bytes) * 10 + scale / 2) / scale);
        return std.fmt.bufPrint(buf, "{d}.{d}{s}", .{ tenths / 10, tenths % 10, names[i] });
    }
    const scale: u64 = switch (unit) {
        .bytes => 1,
        .kib => 1024,
        .mib => 1024 * 1024,
        .human => unreachable,
    };
    return std.fmt.bufPrint(buf, "{d}", .{bytes / scale});
}

fn report(unit: Unit) !void {
    const sys = try cater.monitor.totals();
    const label = switch (unit) {
        .bytes => "Bytes",
        .kib => "KiB",
        .mib => "MiB",
        .human => "Memory",
    };
    try out.print("{s:<7}{s:>12}{s:>12}{s:>12}{s:>12}{s:>12}\n", .{ label, "total", "used", "free", "cached", "slab" });
    try out.print("RAM    ", .{});
    for ([_]u64{ sys.total_bytes, sys.total_bytes -| sys.free_bytes, sys.free_bytes, sys.cached_bytes, sys.slab_bytes }) |bytes| {
        var buf: [32]u8 = undefined;
        try out.print("{s:>12}", .{try amount(bytes, unit, &buf)});
    }
    try out.print("\n", .{});
}

/// Select one unit for all fields without affecting the counters.
pub fn main(argv: []const [:0]const u8) u8 {
    const option: []const u8 = if (argv.len == 1) "-k" else argv[1];
    if (argv.len <= 2) {
        if (std.mem.eql(u8, option, "--help")) {
            cater.io.writeAll(1, usage);
            return 0;
        }
        for ([_][]const u8{ "-b", "-k", "-m", "-h" }, [_]Unit{ .bytes, .kib, .mib, .human }) |name, unit| {
            if (std.mem.eql(u8, option, name)) {
                report(unit) catch |err| return out.failed("free", err);
                return 0;
            }
        }
    }
    cater.io.writeAll(2, usage);
    return 2;
}
