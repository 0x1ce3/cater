//! Layer 0 Linux CPU clocks and resource records on 64-bit targets.
//! Conversion is pure and every unimplemented resource counter is zero.

const std = @import("std");
const Timeval = @import("posix.zig").Timeval;

/// User clock ticks per second, independent of the scheduler tick rate.
pub const user_hz: u64 = 100;

/// Convert only after summing intervals so short bursts are preserved.
pub fn ticks(us: u64) i64 {
    return @intCast(us / (1_000_000 / user_hz));
}

/// CPU clocks share Linux's negative dynamic encoding. The low two
/// bits select total, virtual or scheduling time. Three denotes a device.
pub const CpuClock = struct {
    id: u32 = 0,
    thread: bool = false,
    user_only: bool = false,

    /// Decode a fixed CPU clock or a process or thread clock from libc.
    pub fn decode(raw: u32) error{InvalidArgument}!CpuClock {
        return switch (raw) {
            2 => .{},
            3 => .{ .thread = true },
            else => if (raw & 0x8000_0000 == 0 or raw & 3 == 3)
                error.InvalidArgument
            else
                .{ .id = ~raw >> 3, .thread = raw & 4 != 0, .user_only = raw & 3 == 1 },
        };
    }

    /// Construct a scheduling clock for a PID or TID. Zero selects self.
    pub fn encode(id: u32, thread: bool) error{InvalidArgument}!u32 {
        if (id > 0x0fff_ffff) return error.InvalidArgument;
        return (~id << 3) | if (thread) @as(u32, 6) else 2;
    }
};

/// Linux tms in user clock ticks. Children contribute at final reap.
pub const Tms = extern struct {
    tms_utime: i64 = 0,
    tms_stime: i64 = 0,
    tms_cutime: i64 = 0,
    tms_cstime: i64 = 0,
};

/// Kernel rusage record. libc may reserve more space after the final
/// counter. Only the kernel-defined prefix is read or written.
pub const Rusage = extern struct {
    ru_utime: Timeval = .{},
    ru_stime: Timeval = .{},
    ru_maxrss: i64 = 0,
    ru_ixrss: i64 = 0,
    ru_idrss: i64 = 0,
    ru_isrss: i64 = 0,
    ru_minflt: i64 = 0,
    ru_majflt: i64 = 0,
    ru_nswap: i64 = 0,
    ru_inblock: i64 = 0,
    ru_oublock: i64 = 0,
    ru_msgsnd: i64 = 0,
    ru_msgrcv: i64 = 0,
    ru_nsignals: i64 = 0,
    ru_nvcsw: i64 = 0,
    ru_nivcsw: i64 = 0,
};

test "CPU clock IDs separate the owner, thread bit, virtual time and device clocks" {
    const t = std.testing;
    try t.expectEqual(CpuClock{}, try CpuClock.decode(2));
    try t.expectEqual(CpuClock{ .thread = true }, try CpuClock.decode(3));
    for ([_]u32{ 0, 1, 777, 0x0fff_ffff }) |id| {
        for ([_]bool{ false, true }) |thread| {
            const raw = try CpuClock.encode(id, thread);
            try t.expectEqual(CpuClock{ .id = id, .thread = thread }, try CpuClock.decode(raw));
            try t.expect((try CpuClock.decode(raw - 1)).user_only);
            try t.expectError(error.InvalidArgument, CpuClock.decode(raw + 1));
        }
    }
    try t.expectError(error.InvalidArgument, CpuClock.decode(7));
    try t.expectError(error.InvalidArgument, CpuClock.encode(0x1000_0000, false));
}

test "Linux resource usage layouts and tick conversion" {
    const t = std.testing;
    try t.expectEqual(32, @sizeOf(Tms));
    try t.expectEqual(144, @sizeOf(Rusage));
    try t.expectEqual(32, @offsetOf(Rusage, "ru_maxrss"));
    try t.expectEqual(64, @offsetOf(Rusage, "ru_minflt"));
    try t.expectEqual(136, @offsetOf(Rusage, "ru_nivcsw"));
    try t.expectEqual(0, ticks(9999));
    try t.expectEqual(1, ticks(10_000));
    try t.expectEqual(100, ticks(1_000_000));
    try t.expect(ticks(std.math.maxInt(u64)) > 0);
}
