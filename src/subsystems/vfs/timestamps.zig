//! Layer 3 filesystem time values. The parent filesystem serializes the
//! complete record. No conversion reads a clock or touches user memory.

const std = @import("std");

/// Normalized UTC timestamp. Nanoseconds are in the range 0 through 999999999.
pub const Stamp = struct {
    sec: i64 = 0,
    nsec: u32 = 0,

    /// Convert a kernel wall clock sample without discarding fractions.
    pub fn fromMicros(us: u64) Stamp {
        return .{ .sec = @intCast(us / 1_000_000), .nsec = @intCast(us % 1_000_000 * 1000) };
    }

    /// Return true if this instant strictly follows the other.
    pub fn after(self: Stamp, other: Stamp) bool {
        if (self.sec == other.sec) return self.nsec > other.nsec;
        return self.sec > other.sec;
    }
};

/// A validated request resolves both current-time fields from a single sample.
pub const Value = union(enum) {
    keep,
    now,
    exact: Stamp,

    /// Select the next value under the filesystem lock.
    pub fn resolve(self: Value, old: Stamp, now: Stamp) Stamp {
        return switch (self) {
            .keep => old,
            .now => now,
            .exact => |v| v,
        };
    }
};

/// File access and data modification requests, independent of the Linux ABI.
pub const Update = struct {
    access: Value = .now,
    modify: Value = .now,

    /// A fully omitted pair leaves the change timestamp untouched.
    pub fn omitted(self: Update) bool {
        return self.access == .keep and self.modify == .keep;
    }
};

/// UTC file metadata. Filesystems without a birth time leave it absent.
pub const Times = struct {
    access: Stamp = .{},
    modify: Stamp = .{},
    change: Stamp = .{},
    birth: ?Stamp = null,

    /// Initialize a newly linked file or directory.
    pub fn create(now: Stamp) Times {
        return .{ .access = now, .modify = now, .change = now, .birth = now };
    }

    /// Apply the relative access policy after a successful read.
    pub fn read(self: *Times, now: Stamp) void {
        if (!self.access.after(self.modify) or !self.access.after(self.change) or
            (now.sec -| self.access.sec) >= std.time.s_per_day)
            self.access = now;
    }

    /// Data edits and changes to directory membership update both clocks.
    pub fn write(self: *Times, now: Stamp) void {
        self.modify = now;
        self.change = now;
    }

    /// Resolve explicit dates and omitted fields atomically.
    pub fn apply(self: *Times, update: Update, now: Stamp) void {
        if (update.omitted()) return;
        self.access = update.access.resolve(self.access, now);
        self.modify = update.modify.resolve(self.modify, now);
        self.change = now;
    }
};

test "time updates use one sample, preserve omitted fields and never change birth" {
    const t = std.testing;
    const birth = Stamp.fromMicros(1_900_000_234_567);
    try t.expectEqual(Stamp{ .sec = 1_900_000, .nsec = 234567000 }, birth);
    var times = Times.create(birth);
    const now = Stamp{ .sec = 2_000_000 };
    times.apply(.{ .access = .keep, .modify = .keep }, now);
    try t.expectEqual(Times.create(birth), times);
    times.apply(.{ .access = .keep, .modify = .{ .exact = .{ .sec = -2, .nsec = 500 } } }, now);
    try t.expectEqual(birth, times.access);
    try t.expectEqual(Stamp{ .sec = -2, .nsec = 500 }, times.modify);
    try t.expectEqual(now, times.change);
    times.apply(.{}, now);
    try t.expectEqual(now, times.modify);
    try t.expectEqual(now, times.access);
    try t.expectEqual(birth, times.birth.?);
}

test "relative access updates once per change or day with overflow-safe arithmetic" {
    const t = std.testing;
    var times = Times.create(.{ .sec = 1 });
    times.read(.{ .sec = 1, .nsec = 1 });
    times.read(.{ .sec = 2 });
    try t.expectEqual(1, times.access.nsec);
    times.read(.{ .sec = 86401, .nsec = 1 });
    try t.expectEqual(86401, times.access.sec);
    times.write(.{ .sec = 90000 });
    times.read(.{ .sec = 91000 });
    try t.expectEqual(91000, times.access.sec);
    try t.expectEqual(90000, times.modify.sec);
    times.access.sec = std.math.minInt(i64);
    times.read(.{ .sec = 20 });
    try t.expectEqual(20, times.access.sec);
}
