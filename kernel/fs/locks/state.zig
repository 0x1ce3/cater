//! Layer 3 advisory lock algebra. The owner serializes mutations and retains
//! files. Keys are opaque identities, never pointers to dereference. A failed
//! split leaves all granted records unchanged. No operation allocates memory.

const std = @import("std");

/// Linux byte ranges include both endpoints. A zero length covers future
/// growth through the largest representable signed file position.
pub const eof = std.math.maxInt(i64);

/// Normalized inclusive interval in a regular file.
pub const Range = struct {
    first: u64 = 0,
    last: u64 = eof,

    /// Interpret a signed start and length relative to a sampled base.
    pub fn resolve(base: u64, start: i64, len: i64) error{ InvalidArgument, FileOffsetOverflow }!Range {
        const point = @as(i128, base) + start;
        if (point > eof) return error.FileOffsetOverflow;
        if (point < 0) return error.InvalidArgument;
        if (len < 0) {
            if (point + len < 0) return error.InvalidArgument;
            return .{ .first = @intCast(point + len), .last = @intCast(point - 1) };
        }
        if (len == 0) return .{ .first = @intCast(point) };
        const end = point + len - 1;
        if (end > eof) return error.FileOffsetOverflow;
        return .{ .first = @intCast(point), .last = @intCast(end) };
    }

    /// Encode an absolute result for Linux F_GETLK.
    pub fn length(self: Range) i64 {
        return if (self.last == eof) 0 else @intCast(self.last - self.first + 1);
    }

    fn overlaps(a: Range, b: Range) bool {
        return a.first <= b.last and b.first <= a.last;
    }

    fn touches(a: Range, b: Range) bool {
        return a.first <= b.last + 1 and b.first <= a.last + 1;
    }
};

/// Record locks conflict across POSIX and OFD owners. BSD locks have
/// their own namespace and always cover the entire file.
pub const Kind = enum { posix, ofd, flock };
/// An unlock is a mutation and never appears in a granted record.
pub const Mode = enum { read, write, unlock };

/// A file table owns POSIX locks. A file description owns OFD and BSD
/// locks. The PID is diagnostic only and can change after fork.
pub const Owner = struct {
    kind: Kind,
    key: usize,
    pid: u32,

    fn same(a: Owner, b: Owner) bool {
        return a.kind == b.kind and a.key == b.key;
    }
};

/// One normalized grant or pending request.
pub const Record = struct {
    ino: u64,
    owner: Owner,
    mode: Mode,
    range: Range = .{},

    fn matches(a: Record, b: Record) bool {
        return a.ino == b.ino and a.owner.same(b.owner);
    }

    /// True for two distinct, incompatible owners of an overlapping range.
    pub fn conflicts(a: Record, b: Record) bool {
        if (a.ino != b.ino or (a.owner.kind == .flock) != (b.owner.kind == .flock)) return false;
        if (a.mode == .unlock or b.mode == .unlock or (a.mode == .read and b.mode == .read)) return false;
        return !a.owner.same(b.owner) and a.range.overlaps(b.range);
    }

    fn clipped(self: Record, first: u64, last: u64) Record {
        var result = self;
        result.range = .{ .first = first, .last = last };
        return result;
    }

    /// Linux hides the acquiring PID for open-description range locks.
    pub fn visiblePid(self: Record) i32 {
        return if (self.owner.kind == .ofd) -1 else @bitCast(self.owner.pid);
    }
};

/// A blocked syscall retains its owner. A unique token identifies each
/// waiter even when multiple threads share a descriptor or file table.
pub const Wait = struct {
    token: usize,
    request: Record,
};

/// Two fixed banks make a partial unlock or conversion transactional even
/// at capacity. Only the active bank and live waiter prefix are observable.
pub fn Table(comptime max_locks: usize, comptime max_waits: usize) type {
    return struct {
        const Self = @This();
        const Bank = struct {
            items: [max_locks]Record = undefined,
            len: usize = 0,

            fn add(self: *Bank, rec: Record) error{NoLocks}!void {
                if (self.len == max_locks) return error.NoLocks;
                self.items[self.len] = rec;
                self.len += 1;
            }
        };
        banks: [2]Bank = @splat(.{}),
        active: u1 = 0,
        waiting: [max_waits]Wait = undefined,
        wait_count: usize = 0,

        /// Return a borrowed slice valid until the next mutation.
        pub fn grants(self: *const Self) []const Record {
            const bank = &self.banks[self.active];
            return bank.items[0..bank.len];
        }

        /// Borrow blocked operations under the same synchronization.
        pub fn waits(self: *const Self) []const Wait {
            return self.waiting[0..self.wait_count];
        }

        /// Pick the lowest conflicting offset without exposing internal order.
        pub fn conflict(self: *const Self, req: Record) ?Record {
            var found: ?Record = null;
            for (self.grants()) |rec| {
                if (req.conflicts(rec) and (found == null or rec.range.first < found.?.range.first))
                    found = rec;
            }
            return found;
        }

        /// Whole-file conversions drop the old lock before waiting, even
        /// on a nonblocking failure. Repeating the same operation is a no-op.
        pub fn dropConversion(self: *Self, req: Record) bool {
            if (req.owner.kind != .flock or req.mode == .unlock) return false;
            const bank = &self.banks[self.active];
            for (self.grants(), 0..) |rec, i| {
                if (!rec.matches(req) or rec.mode == req.mode) continue;
                bank.len -= 1;
                bank.items[i] = bank.items[bank.len];
                return true;
            }
            return false;
        }

        /// Apply an uncontended change. Adjacent intervals with identical
        /// ownership and mode stay coalesced. Opposite modes can be split.
        pub fn change(self: *Self, req: Record) error{NoLocks}!bool {
            std.debug.assert(self.conflict(req) == null);
            const dst = &self.banks[self.active ^ 1];
            dst.len = 0;
            var next = req;
            var changed = req.mode != .unlock;
            for (self.grants()) |rec| {
                if (rec.matches(req)) {
                    if (rec.mode == req.mode and rec.range.touches(req.range)) {
                        next.range.first = @min(next.range.first, rec.range.first);
                        next.range.last = @max(next.range.last, rec.range.last);
                        continue;
                    }
                    if (rec.range.overlaps(req.range)) {
                        changed = true;
                        if (rec.range.first < req.range.first)
                            try dst.add(rec.clipped(rec.range.first, req.range.first - 1));
                        if (rec.range.last > req.range.last)
                            try dst.add(rec.clipped(req.range.last + 1, rec.range.last));
                        continue;
                    }
                }
                try dst.add(rec);
            }
            if (next.mode != .unlock) try dst.add(next);
            if (changed) self.active ^= 1;
            return changed;
        }

        /// Remove all process locks for a closed inode, or all OFD and
        /// flock records on the last reference to an open description.
        pub fn release(self: *Self, ino: u64, key: usize, process: bool) bool {
            const bank = &self.banks[self.active];
            var keep: usize = 0;
            for (self.grants()) |rec| {
                if (rec.ino == ino and (rec.owner.kind == .posix) == process and rec.owner.key == key) continue;
                bank.items[keep] = rec;
                keep += 1;
            }
            defer bank.len = keep;
            return keep != bank.len;
        }

        // Follow current blockers across files. Every pending request is
        // examined at most once and no recursion consumes the kernel stack.
        fn cycles(self: *const Self, start: Record) bool {
            if (start.owner.kind != .posix or self.wait_count == 0) return false;
            var seen = std.bit_set.Static(max_waits).empty;
            var queue: [max_waits]usize = undefined;
            var head: usize = 0;
            var tail: usize = 0;
            var req = start;
            while (true) {
                for (self.grants()) |held| {
                    if (held.owner.kind != .posix or !req.conflicts(held)) continue;
                    if (held.owner.same(start.owner)) return true;
                    for (self.waits(), 0..) |wait, i| {
                        if (seen.isSet(i) or !held.owner.same(wait.request.owner)) continue;
                        seen.set(i);
                        queue[tail] = i;
                        tail += 1;
                    }
                }
                if (head == tail) return false;
                req = self.waiting[queue[head]].request;
                head += 1;
            }
        }

        /// Register a blocking request only after confirming a live conflict.
        pub fn block(self: *Self, token: usize, req: Record) error{ NoLocks, Deadlock }!void {
            if (self.wait_count == max_waits) return error.NoLocks;
            if (self.cycles(req)) return error.Deadlock;
            self.waiting[self.wait_count] = .{ .token = token, .request = req };
            self.wait_count += 1;
        }

        /// Grant changes concern any waiter on the inode. Slot removal
        /// alone can invalidate only a POSIX request from that file table.
        pub fn needsWake(self: *const Self, ino: u64, invalidated: ?usize) bool {
            for (self.waits()) |w| {
                if (w.request.ino != ino) continue;
                const owner = w.request.owner;
                if (invalidated == null or (owner.kind == .posix and owner.key == invalidated.?)) return true;
            }
            return false;
        }

        /// Cancel when woken, interrupted or leaving the syscall.
        pub fn cancel(self: *Self, token: usize) void {
            for (self.waits(), 0..) |wait, i| {
                if (wait.token != token) continue;
                self.wait_count -= 1;
                self.waiting[i] = self.waiting[self.wait_count];
                return;
            }
        }
    };
}

const t = std.testing;

fn example(kind: Kind, id: u32, ino: u64, mode: Mode, first: u64, last: u64) Record {
    return .{
        .ino = ino,
        .owner = .{ .kind = kind, .key = id, .pid = id },
        .mode = mode,
        .range = .{ .first = first, .last = last },
    };
}

test "signed lock ranges include both ends and grow past EOF" {
    try t.expectEqual(Range{ .first = 7, .last = 9 }, try Range.resolve(12, -2, -3));
    try t.expectEqual(Range{ .first = 10 }, try Range.resolve(12, -2, 0));
    try t.expectEqual(Range{ .first = 0, .last = 9 }, try Range.resolve(10, 0, -10));
    try t.expectEqual(Range{ .first = eof }, try Range.resolve(0, eof, 1));
    try t.expectEqual(3, (try Range.resolve(0, 7, 3)).length());
    try t.expectEqual(0, (try Range.resolve(0, eof, 1)).length());
    try t.expectError(error.InvalidArgument, Range.resolve(0, 0, -1));
    try t.expectError(error.InvalidArgument, Range.resolve(42, -43, 0));
    try t.expectError(error.InvalidArgument, Range.resolve(0, 0, std.math.minInt(i64)));
    try t.expectError(error.FileOffsetOverflow, Range.resolve(1, eof, 0));
    try t.expectError(error.FileOffsetOverflow, Range.resolve(0, eof, 2));
}

test "partial unlock, conversion and bridging maintain canonical ownership" {
    var locks: Table(4, 4) = .{};
    try t.expect(try locks.change(example(.posix, 1, 7, .read, 1, eof)));
    try t.expect(try locks.change(example(.posix, 1, 7, .write, 3, 6)));
    try t.expectEqual(3, locks.grants().len);
    const query = example(.ofd, 1, 7, .read, 0, eof);
    try t.expectEqual(Range{ .first = 3, .last = 6 }, locks.conflict(query).?.range);
    try t.expect(try locks.change(example(.posix, 1, 7, .unlock, 4, 5)));
    try t.expectEqual(4, locks.grants().len);
    try t.expect(try locks.change(example(.posix, 1, 7, .read, 3, 6)));
    try t.expectEqual(1, locks.grants().len);
    try t.expectEqual(Range{ .first = 1 }, locks.grants()[0].range);
    try t.expect(locks.conflict(query) == null);
    try t.expect(!try locks.change(example(.posix, 1, 7, .unlock, 0, 0)));
}

test "a rejected split preserves the original grant at capacity" {
    var locks: Table(2, 1) = .{};
    const original = example(.ofd, 2, 8, .write, 0, eof);
    _ = try locks.change(original);
    try t.expectError(error.NoLocks, locks.change(example(.ofd, 2, 8, .read, 4, 5)));
    try t.expectEqual(original, locks.grants()[0]);
    _ = try locks.change(example(.posix, 1, 9, .read, 1, 1));
    try t.expectError(error.NoLocks, locks.change(example(.ofd, 2, 8, .unlock, 9, 9)));
    try t.expectEqual(original, locks.grants()[0]);
    try t.expect(locks.release(8, 2, false));
    try t.expectEqual(1, locks.grants().len);
}

test "file table and description owners close independently across namespaces" {
    var locks: Table(8, 2) = .{};
    const bsd = example(.flock, 1, 22, .read, 0, eof);
    const other = example(.flock, 2, 22, .read, 0, eof);
    _ = try locks.change(bsd);
    _ = try locks.change(other);
    _ = try locks.change(example(.posix, 1, 22, .read, 0, eof));
    _ = try locks.change(example(.ofd, 1, 22, .read, 0, eof));
    const exclusive = example(.flock, 1, 22, .write, 0, eof);
    try t.expect(!locks.dropConversion(bsd));
    try t.expect(locks.dropConversion(exclusive));
    try t.expectEqual(other, locks.conflict(exclusive).?);
    const query = example(.posix, 1, 22, .write, 0, eof);
    try t.expectEqual(-1, locks.conflict(query).?.visiblePid());
    try t.expect(!locks.release(21, 1, true));
    try t.expect(locks.release(22, 1, true));
    try t.expect(locks.release(22, 1, false));
    try t.expect(locks.conflict(query) == null);
    try t.expectEqual(1, locks.grants().len);
}

test "deadlock detection follows every conflicting reader and handles cancellation" {
    var locks: Table(12, 3) = .{};
    for (1..4) |i| _ = try locks.change(example(.posix, @intCast(i), i, .write, 0, eof));
    try locks.block(90, example(.posix, 1, 2, .write, 0, eof));
    try locks.block(91, example(.posix, 2, 3, .read, 0, eof));
    try t.expectError(error.Deadlock, locks.block(92, example(.posix, 3, 1, .read, 0, eof)));
    try locks.block(92, example(.ofd, 3, 1, .read, 0, eof));
    try t.expectError(error.NoLocks, locks.block(93, example(.posix, 9, 1, .read, 0, eof)));
    locks.cancel(91);
    try locks.block(93, example(.posix, 3, 1, .read, 0, eof));
    locks.cancel(92);
    locks.cancel(93);
    locks.cancel(90);
    try t.expectEqual(0, locks.waits().len);
    _ = try locks.change(example(.posix, 5, 4, .read, 0, eof));
    _ = try locks.change(example(.posix, 6, 4, .read, 0, eof));
    try locks.block(12, example(.posix, 6, 3, .read, 0, eof));
    try t.expectError(error.Deadlock, locks.block(42, example(.posix, 3, 4, .write, 9, 9)));
}

test "range transformations match a byte oracle across all small intervals" {
    var locks: Table(16, 1) = .{};
    var bytes: [12]Mode = @splat(.unlock);
    var random: u32 = 3251;
    for (0..6000) |_| {
        random = random *% 1664525 +% 1013904223;
        const first = (random >> 10) % bytes.len;
        const last = first + (random >> 4) % (bytes.len - first);
        const mode = ([_]Mode{ .read, .write, .unlock })[random % 3];
        @memset(bytes[first .. last + 1], mode);
        _ = try locks.change(example(.posix, 1, 1, mode, first, last));
        var oracle: [bytes.len]Mode = @splat(.unlock);
        for (locks.grants()) |held| {
            for (oracle[held.range.first .. held.range.last + 1]) |*slot| {
                try t.expect(slot.* == .unlock);
                slot.* = held.mode;
            }
            if (held.range.first > 0) try t.expect(bytes[held.range.first - 1] != held.mode);
            if (held.range.last + 1 < bytes.len) try t.expect(bytes[held.range.last + 1] != held.mode);
        }
        try t.expectEqualSlices(Mode, &bytes, &oracle);
    }
}

test "closing an unrelated slot never wakes an independent file owner" {
    var locks: Table(4, 4) = .{};
    _ = try locks.change(example(.ofd, 9, 7, .write, 1, eof));
    try locks.block(11, example(.posix, 1, 7, .read, 1, 1));
    try locks.block(12, example(.ofd, 2, 7, .read, 1, 1));
    try t.expect(!locks.needsWake(8, null));
    try t.expect(!locks.needsWake(8, 1));
    try t.expect(!locks.needsWake(7, 2));
    try t.expect(locks.needsWake(7, 1));
    locks.cancel(11);
    try t.expect(!locks.needsWake(7, 1));
    try t.expect(locks.needsWake(7, null));
    locks.cancel(12);
    try t.expect(!locks.needsWake(7, null));
}
