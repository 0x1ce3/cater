//! Bounded fixed-capacity FIFO ring buffer.
//!
//! Designed for freestanding kernel subsystems (serial RX buffers, kernel log
//! history, and bounded queues) with zero heap allocation. Callers are
//! responsible for external synchronization when accessed from multiple CPUs.

const std = @import("std");

/// Fixed-capacity FIFO circular queue storing elements of type `T`.
pub fn RingBuffer(comptime T: type, comptime capacity: usize) type {
    comptime {
        if (capacity == 0) @compileError("RingBuffer capacity must be greater than zero");
    }

    return struct {
        const Self = @This();

        items: [capacity]T = undefined,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,

        /// Returns the number of elements currently stored.
        pub fn len(self: *const Self) usize {
            return self.count;
        }

        /// Returns true if the buffer contains no elements.
        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }

        /// Returns true if the buffer cannot accept another element without overwriting.
        pub fn isFull(self: *const Self) bool {
            return self.count == capacity;
        }

        /// Appends `value` to the back of the queue. Returns `error.Full` if full.
        pub fn push(self: *Self, value: T) error{Full}!void {
            if (self.isFull()) return error.Full;
            self.items[self.tail] = value;
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
        }

        /// Appends `value`, evicting the oldest element if the buffer is full.
        pub fn pushOverwrite(self: *Self, value: T) void {
            if (self.isFull()) {
                self.head = (self.head + 1) % capacity;
                self.count -= 1;
            }
            self.items[self.tail] = value;
            self.tail = (self.tail + 1) % capacity;
            self.count += 1;
        }

        /// Removes and returns the oldest element, or `null` if empty.
        pub fn pop(self: *Self) ?T {
            if (self.isEmpty()) return null;
            const value = self.items[self.head];
            self.head = (self.head + 1) % capacity;
            self.count -= 1;
            return value;
        }

        /// Returns a pointer to the oldest element without removing it, or `null`.
        pub fn peek(self: *const Self) ?*const T {
            if (self.isEmpty()) return null;
            return &self.items[self.head];
        }

        /// Resets the queue to empty.
        pub fn clear(self: *Self) void {
            self.head = 0;
            self.tail = 0;
            self.count = 0;
        }
    };
}

test "ring buffer FIFO ordering, wraparound, and overwrite" {
    const testing = std.testing;
    var rb: RingBuffer(u32, 4) = .{};

    try testing.expect(rb.isEmpty());
    try rb.push(10);
    try rb.push(20);
    try rb.push(30);
    try rb.push(40);
    try testing.expect(rb.isFull());
    try testing.expectError(error.Full, rb.push(50));

    try testing.expectEqual(@as(?u32, 10), rb.pop());
    try testing.expectEqual(@as(?u32, 20), rb.pop());

    try rb.push(50);
    try rb.push(60);
    rb.pushOverwrite(70); // Evicts 30

    try testing.expectEqual(@as(?u32, 40), rb.pop());
    try testing.expectEqual(@as(?u32, 50), rb.pop());
    try testing.expectEqual(@as(?u32, 60), rb.pop());
    try testing.expectEqual(@as(?u32, 70), rb.pop());
    try testing.expectEqual(@as(?u32, null), rb.pop());
}
