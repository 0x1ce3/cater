//! Userspace support for the U-mode integration suites. Child descriptors
//! and output buffers belong to a single test until its wait completes.

const std = @import("std");
const cater = @import("cater");

/// Number of guest suites required before poweroff.
pub const count = 272;

/// Generate a consistent progress marker for the host runner.
pub inline fn passed(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("[UTEST] [PASS {d}/{d}] ", .{ n, count });
}

/// Read-only `.rodata` sentinel used to verify `SUM=0` `usercopy` rejects writes to RO user memory.
pub const ro_sentinel: []const u8 = "CATER-RODATA-IMMUTABLE-GUARD-2026";

/// Stop QEMU with a failure status if the condition is false.
pub fn assert(cond: bool, msg: []const u8) void {
    if (!cond) {
        cater.io.eprint("[UTEST] FAIL: {s}\n", .{msg});
        cater.native.debugPoweroff(1);
    }
}

/// Capture both output streams from the actual installed command.
pub fn tool(argv: [:null]const ?[*:0]const u8, code: u8, expected: []const u8) void {
    captureTool(argv, null, code, expected, false);
}

/// Run a command and check its output and wait status.
pub const captureTool = @import("command.zig").captureTool;

/// Require identical output under both musl link modes.
pub fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        captureTool(&.{ path, flag }, null, 0, expected, true);
}
