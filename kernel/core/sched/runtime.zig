//! Layer 1 per-thread CPU accounting. The home run queue owns transitions
//! and observations. Time is supplied by the scheduler for deterministic
//! tests and to charge a handoff against a single monotonic timestamp.

const std = @import("std");

/// Lifetime CPU use and events attributed to one or more threads.
pub const Counters = struct {
    user_us: u64 = 0,
    system_us: u64 = 0,
    voluntary: u64 = 0,
    involuntary: u64 = 0,
    minor_faults: u64 = 0,
    major_faults: u64 = 0,

    /// Merge disjoint lifetimes without allowing counters to wrap.
    pub fn add(self: *Counters, other: Counters) void {
        inline for (@typeInfo(Counters).@"struct".field_names) |name| {
            @field(self, name) +|= @field(other, name);
        }
    }

    /// Sum of scheduled time in either execution mode.
    pub fn cpuUs(self: Counters) u64 {
        return self.user_us +| self.system_us;
    }
};

/// A suspended task accumulates no time while waiting to be scheduled.
pub const Runtime = struct {
    totals: Counters = .{},
    since_us: u64 = 0,
    mode: enum { off, user, system } = .off,

    /// Read through the current interval without changing its start.
    pub fn snapshot(self: Runtime, now: u64) Counters {
        var value = self.totals;
        const elapsed = now -| self.since_us;
        switch (self.mode) {
            .off => {},
            .user => value.user_us +|= elapsed,
            .system => value.system_us +|= elapsed,
        }
        return value;
    }

    /// Account a trap, a return to the user or a dispatch onto a CPU.
    pub fn enter(self: *Runtime, user: bool, now: u64) void {
        self.totals = self.snapshot(now);
        self.mode = if (user) .user else .system;
        self.since_us = now;
    }

    /// Charge only real switches. Runnable threads were preempted or
    /// yielded, blocked threads gave up the CPU to wait for a condition.
    pub fn pause(self: *Runtime, runnable: bool, now: u64) void {
        self.totals = self.snapshot(now);
        self.mode = .off;
        if (runnable) self.totals.involuntary +|= 1 else self.totals.voluntary +|= 1;
    }
};

test "sampling on another hart never consumes a running interval" {
    var clock: Runtime = .{};
    try std.testing.expectEqual(0, clock.snapshot(100).cpuUs());
    clock.enter(false, 100);
    clock.enter(true, 107);
    try std.testing.expectEqual(13, clock.snapshot(120).user_us);
    try std.testing.expectEqual(18, clock.snapshot(125).user_us);
    clock.enter(false, 132);
    clock.pause(false, 135);
    const paused = clock.snapshot(100_000);
    try std.testing.expectEqual(25, paused.user_us);
    try std.testing.expectEqual(10, paused.system_us);
    try std.testing.expectEqual(1, paused.voluntary);
    clock.enter(false, 100_005);
    clock.pause(true, 100_009);
    const last = clock.snapshot(110_000);
    try std.testing.expectEqual(39, last.cpuUs());
    try std.testing.expectEqual(1, last.involuntary);
}

test "thread totals merge by field and never wrap backwards" {
    var counters: Counters = .{ .system_us = std.math.maxInt(u64), .minor_faults = 10 };
    counters.add(.{ .user_us = 2, .system_us = 1, .major_faults = 1, .minor_faults = 3 });
    try std.testing.expectEqual(std.math.maxInt(u64), counters.cpuUs());
    try std.testing.expectEqual(13, counters.minor_faults);
    try std.testing.expectEqual(1, counters.major_faults);
}
