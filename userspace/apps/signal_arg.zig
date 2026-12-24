//! Shared userspace command arguments. Parse only complete unsigned
//! numbers and named signals before sending anything to a process.

const std = @import("std");
const mem = std.mem;

/// Parse a complete decimal argument without signs or separators.
pub const decimal = @import("decimal.zig").decimal;

/// Resolve a Linux signal name or number in the supported mask.
pub fn signal(arg: []const u8) !u32 {
    const name = if (mem.startsWith(u8, arg, "SIG")) arg[3..] else arg;
    const names = [_][]const u8{
        "HUP",  "INT",    "QUIT", "ILL",   "TRAP", "ABRT", "BUS",  "FPE",
        "KILL", "USR1",   "SEGV", "USR2",  "PIPE", "ALRM", "TERM", "STKFLT",
        "CHLD", "CONT",   "STOP", "TSTP",  "TTIN", "TTOU", "URG",  "XCPU",
        "XFSZ", "VTALRM", "PROF", "WINCH", "IO",   "PWR",  "SYS",
    };
    for (names, 1..) |item, n| if (mem.eql(u8, name, item)) return @intCast(n);
    const n = try decimal(arg);
    if (n == 0 or n > 64) return error.InvalidSignal;
    return @intCast(n);
}

test "job control signals retain their Linux numbers" {
    try std.testing.expectEqual(18, try signal("CONT"));
    try std.testing.expectEqual(19, try signal("SIGSTOP"));
    try std.testing.expectEqual(20, try signal("TSTP"));
    try std.testing.expectEqual(28, try signal("WINCH"));
    try std.testing.expectError(error.InvalidNumber, decimal("-1"));
    try std.testing.expectError(error.InvalidNumber, signal("SIG"));
}
