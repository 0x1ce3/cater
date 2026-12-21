//! Layer 3 deadline arithmetic shared by timer descriptors and process
//! timers. The owner serializes updates and supplies samples of one clock.

const std = @import("std");
const abi = @import("../abi/posix.zig");

fn nanos(ts: abi.Timespec) !u64 {
    if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= std.time.ns_per_s) return error.InvalidArgument;
    return @as(u64, @intCast(ts.tv_sec)) *| std.time.ns_per_s +| @as(u64, @intCast(ts.tv_nsec));
}

fn split(ns: u64) abi.Timespec {
    return .{ .tv_sec = @intCast(ns / std.time.ns_per_s), .tv_nsec = @intCast(ns % std.time.ns_per_s) };
}

/// One-shot or periodic timer. Absolute nanosecond deadlines preserve
/// phase when the scheduler wakes a reader after multiple periods.
pub const Timer = struct {
    next_ns: ?u64 = null,
    interval_ns: u64 = 0,
    origin_ns: u64 = 0,

    /// Prepare a complete replacement. An initial zero disarms the timer.
    pub fn arm(spec: abi.ItimerSpec, absolute: bool, now_ns: u64) !Timer {
        return armAt(spec, absolute, now_ns, 0);
    }

    /// Preserve the phase of an absolute wall timer even when its first
    /// expiration predates boot. Relative timers use elapsed time throughout.
    pub fn armAt(spec: abi.ItimerSpec, absolute: bool, now_ns: u64, origin_ns: u64) !Timer {
        const value = try nanos(spec.value);
        return .{
            .next_ns = if (value == 0) null else if (absolute) value else now_ns +| value,
            .interval_ns = try nanos(spec.interval),
            .origin_ns = if (absolute) origin_ns else 0,
        };
    }

    /// Count missed intervals without iterating over the number of ticks.
    pub fn expired(self: Timer, now_ns: u64) u64 {
        const next = self.next_ns orelse return 0;
        const now = self.origin_ns +| now_ns;
        if (now < next) return 0;
        if (self.interval_ns == 0) return 1;
        return 1 + (now - next) / self.interval_ns;
    }

    /// Advance by the number of expirations acknowledged by the owner.
    pub fn consume(self: *Timer, count: u64) void {
        if (count == 0) return;
        if (self.interval_ns == 0) {
            self.next_ns = null;
        } else {
            const increment = count *| self.interval_ns;
            self.next_ns = std.math.add(u64, self.next_ns.?, increment) catch null;
        }
    }

    /// Report the next future expiration without consuming pending events.
    pub fn current(self: Timer, now_ns: u64) abi.ItimerSpec {
        var snapshot = self;
        snapshot.consume(self.expired(now_ns));
        return .{
            .interval = split(self.interval_ns),
            .value = split(if (snapshot.next_ns) |next| next -| (self.origin_ns +| now_ns) else 0),
        };
    }

    /// Round the absolute wake time upward to a scheduler microsecond.
    pub fn deadline(self: Timer) u64 {
        const next = (self.next_ns orelse return std.math.maxInt(u64)) -| self.origin_ns;
        return next / 1000 + @as(u64, @intFromBool(next % 1000 != 0));
    }
};

test "relative timers preserve phase across late, failed and delayed reads" {
    const t = std.testing;
    var timer = try Timer.arm(.{ .value = .{ .tv_nsec = 500 }, .interval = .{ .tv_nsec = 900 } }, false, 1000);
    try t.expectEqual(2, timer.deadline());
    try t.expectEqual(0, timer.expired(1499));
    try t.expectEqual(1, timer.expired(1500));
    try t.expectEqual(900, timer.current(1500).value.tv_nsec);
    try t.expectEqual(800, timer.current(3400).value.tv_nsec);
    try t.expectEqual(3, timer.expired(3400));
    timer.consume(3);
    try t.expectEqual(4200, timer.next_ns.?);
    try t.expectEqual(2, timer.expired(5400));
    try t.expectEqual(900, timer.current(5400).interval.tv_nsec);
}

test "one-shot and disarmed timers preserve unread expiration counts" {
    const t = std.testing;
    var timer = try Timer.arm(.{ .value = .{ .tv_nsec = 1 } }, true, 600);
    try t.expectEqual(0, timer.current(600).value.tv_nsec);
    try t.expectEqual(1, timer.expired(700));
    timer.consume(1);
    try t.expectEqual(0, timer.expired(701));
    try t.expectEqual(std.math.maxInt(u64), timer.deadline());
    timer = try Timer.arm(.{ .interval = .{ .tv_sec = 2 } }, false, 10000);
    try t.expectEqual(0, timer.expired(std.math.maxInt(u64)));
    try t.expectEqual(2, timer.current(20000).interval.tv_sec);
}

test "timer validation and extreme deadlines cannot wrap into the past" {
    const t = std.testing;
    try t.expectError(error.InvalidArgument, Timer.arm(.{ .value = .{ .tv_sec = -1 } }, false, 0));
    try t.expectError(error.InvalidArgument, Timer.arm(.{ .interval = .{ .tv_nsec = 1_000_000_000 } }, true, 0));
    var timer = try Timer.arm(.{ .value = .{ .tv_sec = std.math.maxInt(i64) }, .interval = .{ .tv_nsec = 1 } }, false, 100);
    try t.expectEqual(std.math.maxInt(u64), timer.next_ns.?);
    try t.expectEqual(0, timer.expired(101));
    timer.consume(1);
    try t.expectEqual(null, timer.next_ns);
    timer = try Timer.arm(.{ .value = .{ .tv_nsec = 1 }, .interval = .{ .tv_nsec = 1 } }, true, 0);
    try t.expectEqual(std.math.maxInt(u64), timer.expired(std.math.maxInt(u64)));
}

test "absolute Unix timers keep missed ticks and sub-microsecond phase across boot" {
    const t = std.testing;
    const epoch = 1_700_000_000 * std.time.ns_per_s;
    var timer = try Timer.armAt(.{
        .value = .{ .tv_sec = 1_699_999_996, .tv_nsec = 1250 },
        .interval = .{ .tv_sec = 1 },
    }, true, 1000, epoch);
    try t.expectEqual(0, timer.deadline());
    try t.expectEqual(4, timer.expired(1000));
    try t.expectEqual(250, timer.current(1000).value.tv_nsec);
    timer.consume(4);
    try t.expectEqual(2, timer.deadline());
    try t.expectEqual(0, timer.expired(1249));
    try t.expectEqual(1, timer.expired(1250));
    timer = try Timer.armAt(.{ .value = .{ .tv_nsec = 1 } }, false, 1000, epoch);
    try t.expectEqual(0, timer.expired(1000));
    try t.expectEqual(2, timer.deadline());
    try t.expectEqual(1, timer.expired(1001));
    timer = try Timer.armAt(.{}, true, 10, epoch);
    try t.expectEqual(0, timer.expired(10));
    try t.expectEqual(std.math.maxInt(u64), timer.deadline());
}
