//! Select and launch PID 1 once on the BSP after publishing the mounts.
//! The process loader copies the borrowed boot command line.

const std = @import("std");
const log = @import("../core/diagnostics/log.zig");
const process = @import("../process/process.zig");

/// Start the normal session or the init override selected by the loader.
pub fn launch(cmdline: []const u8, online: usize) void {
    const init_path = parseInitPath(cmdline);
    const init_pid = process.spawnFromVfs(
        .{ .initial = &@import("../tty/console.zig").device().control },
        init_path,
        &.{init_path},
        &.{ "PATH=/bin", "TERM=ansi" },
    ) catch |e| {
        log.fatal(.boot, "Failed to spawn PID 1 '{s}': {s}", .{ init_path, @errorName(e) });
        @panic("PID 1 spawn failed");
    };
    log.info(.boot, "Cater Kernel ready on {d} CPUs; spawned PID {d} ({s}) in U-mode", .{
        online,
        init_pid,
        init_path,
    });
}

fn parseInitPath(cmdline: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, cmdline, ' ');
    while (it.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "init=")) {
            const val = tok["init=".len..];
            if (val.len > 0) return val;
        }
    }
    return "/bin/init";
}
