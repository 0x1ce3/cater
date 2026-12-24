//! Layer 0 Linux time records. Conversion checks bounds before arithmetic.
//! These by-value layouts have no dependency on syscall dispatch or clocks.

const std = @import("std");

/// Linux 64-bit timeval. Zero disables the receive deadline.
pub const Timeval = extern struct {
    tv_sec: i64 = 0,
    tv_usec: i64 = 0,

    /// Rejects non-normalized and overflowing intervals before conversion.
    pub fn toMicros(self: Timeval) error{InvalidArgument}!u64 {
        if (self.tv_sec < 0 or self.tv_usec < 0 or self.tv_usec >= 1_000_000) return error.InvalidArgument;
        const sec = std.math.mul(u64, @intCast(self.tv_sec), 1_000_000) catch return error.InvalidArgument;
        return std.math.add(u64, sec, @intCast(self.tv_usec)) catch return error.InvalidArgument;
    }

    /// Returns a normalized interval in seconds and microseconds.
    pub fn fromMicros(us: u64) Timeval {
        return .{ .tv_sec = @intCast(us / 1_000_000), .tv_usec = @intCast(us % 1_000_000) };
    }
};

/// POSIX `timespec` structure (`clock_gettime`, `nanosleep`).
pub const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i64 = 0,

    /// Round positive fractions up to one clock unit and saturate long waits.
    pub fn waitMicros(self: Timespec) error{InvalidArgument}!u64 {
        if (self.tv_sec < 0 or self.tv_nsec < 0 or self.tv_nsec >= 1_000_000_000) return error.InvalidArgument;
        return @as(u64, @intCast(self.tv_sec)) *| 1_000_000 +| @as(u64, @intCast(self.tv_nsec + 999)) / 1000;
    }
};

/// Linux itimerval with microsecond fractions.
pub const ItimerVal = extern struct {
    interval: Timeval = .{},
    value: Timeval = .{},
};

/// A relative interval and an initial expiration time for timerfd or timer_settime.
pub const ItimerSpec = extern struct {
    interval: Timespec = .{},
    value: Timespec = .{},
};
