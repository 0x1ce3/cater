//! Userspace suite reporting. The single test runner owns the serial
//! progress stream and stops the guest on the first failed assertion.

const std = @import("std");
const cater = @import("cater");

/// Expected bytes for read, transfer and EOF checks on the default rootfs.
pub const greeting = "Welcome to Cater!\n";

/// Number of guest suites required before poweroff.
pub const count = 279;

/// Generate a consistent progress marker for the host runner.
pub inline fn passed(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("[UTEST] [PASS {d}/{d}] ", .{ n, count });
}

/// Read-only `.rodata` sentinel used to verify `usercopy` rejects writes to protected memory.
pub const ro_sentinel: []const u8 = "CATER-RODATA-IMMUTABLE-GUARD-2026";

/// Stop QEMU with a failure status if the condition is false.
pub fn assert(cond: bool, msg: []const u8) void {
    if (!cond) {
        cater.io.eprint("[UTEST] FAIL: {s}\n", .{msg});
        cater.native.debugPoweroff(1);
    }
}
