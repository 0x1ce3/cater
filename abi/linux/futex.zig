//! Linux ABI futex operations and robust-list layout. Validation never
//! dereferences user pointers or modifies a wait queue.

const std = @import("std");
const Sys = @import("syscall.zig").Sys;

/// Linux futex commands and modifiers supported by the kernel.
pub const Futex = struct {
    /// Compare and wait with an optional relative timeout.
    pub const wait: u32 = 0;
    /// Notify a bounded number of waiters.
    pub const wake: u32 = 1;
    /// Wake a prefix of a queue and transfer more waiters.
    pub const requeue: u32 = 3;
    /// Require a matching source value before requeueing.
    pub const cmp_requeue: u32 = 4;
    /// Update the second word and wake one or both queues atomically.
    pub const wake_op: u32 = 5;
    /// Subscribe to selected wake bits with an absolute deadline.
    pub const wait_bitset: u32 = 9;
    /// Notify only waiters with intersecting bits.
    pub const wake_bitset: u32 = 10;
    /// Use a process-local key even on a shared mapping.
    pub const private: u32 = 128;
    /// Select the realtime clock for an absolute wait.
    pub const clock_realtime: u32 = 256;
    /// A wake mask matching all waiters.
    pub const any: u32 = 0xffff_ffff;

    /// Linux FUTEX_WAKE_OP operands are signed twelve-bit literals.
    pub const WakeOp = struct {
        op: enum(u3) { set, add, bit_or, bit_clear, bit_xor },
        cmp: enum(u4) { eq, ne, lt, le, gt, ge },
        operand: u32,
        value: i32,

        /// Reject unassigned operation and comparison codes before a write.
        pub fn decode(raw: u32) ?WakeOp {
            const code: u3 = @truncate(raw >> 28);
            const cmp: u4 = @truncate(raw >> 24);
            if (code > 4 or cmp > 5) return null;
            const arg: i12 = @bitCast(@as(u12, @truncate(raw >> 12)));
            const val: i12 = @bitCast(@as(u12, @truncate(raw)));
            return .{
                .op = @fromBackingInt(@intCast(code)),
                .cmp = @fromBackingInt(@intCast(cmp)),
                .operand = if (raw >> 31 != 0) @as(u32, 1) << @as(u5, @truncate(raw >> 12)) else @bitCast(@as(i32, arg)),
                .value = val,
            };
        }

        /// Compute the replacement modulo one unsigned 32-bit word.
        pub fn replacement(self: WakeOp, old: u32) u32 {
            return switch (self.op) {
                .set => self.operand,
                .add => old +% self.operand,
                .bit_or => old | self.operand,
                .bit_clear => old & ~self.operand,
                .bit_xor => old ^ self.operand,
            };
        }

        /// Test the previous signed value before waking the second queue.
        pub fn matches(self: WakeOp, before: u32) bool {
            const v: i32 = @bitCast(before);
            return switch (self.cmp) {
                .eq => v == self.value,
                .ne => v != self.value,
                .lt => v < self.value,
                .le => v <= self.value,
                .gt => v > self.value,
                .ge => v >= self.value,
            };
        }
    };
};

/// Linux futex_waitv supports at most 128 independent comparisons.
pub const FutexWait = extern struct {
    value: u64,
    address: u64,
    flags: u32 = word_size,
    reserved: u32 = 0,

    /// FUTEX_32 identifies a 32-bit word even on a 64-bit guest.
    pub const word_size: u32 = 2;
    /// Maximum descriptors in a single wait.
    pub const limit = 128;

    /// Keep reserved bits clear and reject upper bits in narrow operands.
    pub fn valid(self: FutexWait) bool {
        return self.reserved == 0 and self.flags & ~Futex.private == word_size and self.value <= std.math.maxInt(u32);
    }
};

test "futex wait vector layout, flags and unsigned input range match Linux" {
    const t = std.testing;
    try t.expectEqual(449, Sys.futex_waitv);
    try t.expectEqual(24, @sizeOf(FutexWait));
    try t.expectEqual(8, @offsetOf(FutexWait, "address"));
    try t.expectEqual(16, @offsetOf(FutexWait, "flags"));
    var item = FutexWait{ .value = 0xffff_ffff, .address = 0x4000 };
    try t.expect(item.valid());
    item.flags |= Futex.private;
    try t.expect(item.valid());
    item.value += 1;
    try t.expect(!item.valid());
    item.value = 0;
    item.reserved = 1;
    try t.expect(!item.valid());
    item.reserved = 0;
    item.flags = 0;
    try t.expect(!item.valid());
}

/// Linux robust_list_head on a 64-bit user ABI.
pub const RobustListHead = extern struct {
    next: u64,
    futex_offset: i64,
    pending: u64,
};

test "futex wake operation sign extension, shift and previous value comparison" {
    const t = std.testing;
    const add = Futex.WakeOp.decode(0x12fff000).?;
    try t.expectEqual(@as(u32, 0xffff_ffff), add.replacement(0));
    try t.expect(add.matches(0xffff_ffff) and !add.matches(1));
    const bit = Futex.WakeOp.decode(0xa001ffff).?;
    try t.expectEqual(@as(u32, 0x8000_0001), bit.replacement(1));
    try t.expect(bit.matches(0xffff_ffff));
    try t.expect(Futex.WakeOp.decode(0x0600_0000) == null);
    try t.expect(Futex.WakeOp.decode(0x7000_0000) == null);
}
