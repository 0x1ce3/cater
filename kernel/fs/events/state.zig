//! Layer 3 arithmetic for event descriptors. Callers serialize changes.
//! Reads commit only after usercopy makes the entire record visible.

const std = @import("std");

/// Reuse the same deadline arithmetic as signal timers.
pub const Timer = @import("../../core/deadline.zig").Timer;

/// Linux reserves the all-ones eventfd value for kernel overflow.
pub const maximum = std.math.maxInt(u64) - 1;

/// User-writable counter shared by all aliases of an event descriptor.
pub const Counter = struct {
    value: u64,
    semaphore: bool,

    /// Reject all ones and report insufficient credit without mutation.
    pub fn add(self: *Counter, increment: u64) !void {
        if (increment > maximum) return error.InvalidArgument;
        if (increment > maximum - self.value) return error.WouldBlock;
        self.value += increment;
    }

    /// A zero result means the reader must wait.
    pub fn sample(self: Counter) u64 {
        return if (self.semaphore) @min(1, self.value) else self.value;
    }
};

test "event counter rejects overflow and keeps increments during a reserved read" {
    const t = std.testing;
    var counter = Counter{ .value = maximum - 1, .semaphore = false };
    const pending = counter.sample();
    try counter.add(1);
    try counter.add(0);
    try t.expectError(error.WouldBlock, counter.add(1));
    try t.expectError(error.InvalidArgument, counter.add(std.math.maxInt(u64)));
    try t.expectEqual(maximum, counter.value);
    counter.value -= pending;
    try t.expectEqual(1, counter.sample());
    counter.semaphore = true;
    try counter.add(4);
    try t.expectEqual(1, counter.sample());
    counter.value -= counter.sample();
    try t.expectEqual(4, counter.value);
}
