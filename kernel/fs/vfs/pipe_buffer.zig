//! Layer 3 bounded pipe storage. The caller owns synchronization.
//! A single reader can borrow a prefix while writers append. A resize
//! preserves the logical prefix and never invalidates a borrowed slice.

const std = @import("std");

/// Atomic pipe writes and initial storage occupy one page.
pub const minimum = 4096;
/// Bound memory consumption per pipe independently of the descriptor count.
pub const maximum = 65536;

/// Linux reports the actual power-of-two allocation to the caller.
pub fn rounded(bytes: u64) error{CapacityLimit}!usize {
    if (bytes > maximum) return error.CapacityLimit;
    return std.math.ceilPowerOfTwoAssert(usize, @intCast(@max(minimum, bytes)));
}

/// Borrowed ring memory. Only copies escape the ring lock. Claimed data
/// still contributes to FIONREAD and occupies space until commit.
pub const Buffer = struct {
    storage: []u8,
    head: usize = 0,
    len: usize = 0,
    claimed: usize = 0,

    /// The caller must provide a nonempty backing allocation.
    pub fn space(self: Buffer) usize {
        return self.storage.len - self.len;
    }

    /// Append an entire atomic write or the prefix that fits a transfer.
    pub fn append(self: *Buffer, bytes: []const u8, atomic: bool) usize {
        if (atomic and bytes.len > self.space()) return 0;
        const n = @min(bytes.len, self.space());
        const tail = (self.head + self.len) % self.storage.len;
        const first = @min(n, self.storage.len - tail);
        @memcpy(self.storage[tail..][0..first], bytes[0..first]);
        @memcpy(self.storage[0 .. n - first], bytes[first..n]);
        self.len += n;
        return n;
    }

    fn copy(self: Buffer, dst: []u8) void {
        const first = @min(dst.len, self.storage.len - self.head);
        @memcpy(dst[0..first], self.storage[self.head..][0..first]);
        @memcpy(dst[first..], self.storage[0 .. dst.len - first]);
    }

    /// Copy an exclusive prefix. Return zero for an empty or busy queue.
    pub fn claim(self: *Buffer, dst: []u8) usize {
        if (self.claimed != 0) return 0;
        self.claimed = @min(dst.len, self.len);
        self.copy(dst[0..self.claimed]);
        return self.claimed;
    }

    /// Consume exactly the accepted bytes. A failed copy or tee consumes none.
    pub fn finish(self: *Buffer, count: usize) void {
        std.debug.assert(self.claimed != 0 and count <= self.claimed);
        self.head = (self.head + count) % self.storage.len;
        self.len -= count;
        self.claimed = 0;
    }

    /// The caller allocates first and frees the retired backing after unlock.
    pub fn replace(self: *Buffer, storage: []u8) error{Busy}![]u8 {
        if (self.len > storage.len) return error.Busy;
        self.copy(storage[0..self.len]);
        const retired = self.storage;
        self.storage = storage;
        self.head = 0;
        return retired;
    }
};

const t = std.testing;

test "capacity rounds up to a page power and bounds huge requests" {
    for (0..maximum + 1) |n| {
        const size = try rounded(n);
        try t.expect(std.math.isPowerOfTwo(size));
        try t.expect(size >= n and size <= maximum and size >= minimum);
        try t.expect(size == minimum or size / 2 < n);
    }
    try t.expectError(error.CapacityLimit, rounded(maximum + 1));
    try t.expectError(error.CapacityLimit, rounded(std.math.maxInt(u64)));
}

test "read cancellation, a short commit and resize preserve a wrapping prefix" {
    var small: [8]u8 = undefined;
    var large: [16]u8 = undefined;
    var out: [16]u8 = undefined;
    var q: Buffer = .{ .storage = &small };
    try t.expectEqual(6, q.append("abcdef", true));
    try t.expectEqual(4, q.claim(out[0..4]));
    try t.expectEqual(0, q.claim(&out));
    try t.expectEqual(0, q.append("ghi", true));
    try t.expectEqual(2, q.append("ghi", false));
    q.finish(0);
    try t.expectEqual(8, q.claim(&out));
    try t.expectEqualStrings("abcdefgh", out[0..8]);
    q.finish(5);
    try t.expectEqual(5, q.append("ijklm", true));
    try t.expectEqual(4, q.claim(out[0..4]));
    try t.expectEqualStrings("fghi", out[0..4]);
    try t.expect((try q.replace(&large)).ptr == small[0..].ptr);
    try t.expectEqual(0, q.claim(&out));
    try t.expectEqual(3, q.append("nop", true));
    try t.expectError(error.Busy, q.replace(&small));
    q.finish(3);
    try t.expect((try q.replace(&small)).ptr == large[0..].ptr);
    try t.expectEqual(8, q.claim(&out));
    try t.expectEqualStrings("ijklmnop", out[0..8]);
    q.finish(8);
    try t.expectEqual(8, q.space());
}

test "every head position supports atomic writes and partial delivery" {
    const pattern = "abcdefghijklmnop";
    for (0..16) |head| {
        for (0..17) |used| {
            var storage: [16]u8 = undefined;
            var q: Buffer = .{ .storage = &storage, .head = head };
            var bytes: [16]u8 = undefined;
            try t.expectEqual(used, q.append(pattern[0..used], true));
            if (used != 0) {
                try t.expectEqual(used, q.claim(&bytes));
                try t.expectEqualStrings(pattern[0..used], bytes[0..used]);
                try t.expectEqual(0, q.append(pattern, true));
                q.finish(used / 2);
            }
            try t.expectEqual(16 - used, q.append(pattern[used..], true));
            try t.expectEqual(16 - used / 2, q.claim(&bytes));
            try t.expectEqualStrings(pattern[used / 2 ..], bytes[0 .. 16 - used / 2]);
        }
    }
}
