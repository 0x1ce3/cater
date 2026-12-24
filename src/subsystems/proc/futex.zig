//! Layer 3 futex wait queues. Compare and register under the queue lock,
//! nested inside the VM lock. No user fault or scheduler sleep holds either.
//! Process-local keys survive CoW. Shared keys pin a physical frame so an
//! eviction cannot redirect a wake to an unrelated page.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const time = @import("../../ke/time.zig");
const io_wait = @import("../../ke/sync/io_wait.zig");
const mm = @import("../../mm/address_space.zig");
const frame = @import("../../mm/frame.zig");
const Word = @import("../../mm/usercopy.zig").AtomicWord;

const Key = union(enum) {
    local: struct { space: *const anyopaque, address: u64 },
    shared: mm.PhysAddr,

    fn of(word: Word, private: bool) Key {
        if (!private and word.page.shared) return .{ .shared = word.page.phys.add(word.address % mm.page_size) };
        return .{ .local = .{ .space = word.page.space, .address = word.address } };
    }

    fn retain(self: Key) void {
        if (self == .shared) frame.incRef(self.shared.alignDown(mm.page_size));
    }

    fn release(self: Key) void {
        if (self == .shared) _ = frame.decRef(self.shared.alignDown(mm.page_size));
    }
};

const Entry = struct {
    node: std.DoublyLinkedList.Node = .{},
    key: Key,
    bits: u32,
    group: *Group,
    index: u32,

    fn matches(self: *const Entry, key: Key, bits: u32, now: u64) bool {
        return self.group.winner == null and self.group.deadline > now and
            self.bits & bits != 0 and std.meta.eql(self.key, key);
    }
};

var lock = spinlock.IrqSpinLock.init(.object_handle);
var active: std.DoublyLinkedList = .{};

// A scalar wait and a vector share one completion and one scheduler key.
// The queue lock serializes the winner with publication, moves and removal.
const Group = struct {
    entries: []Entry,
    used: usize = 0,
    deadline: u64,
    winner: ?u32 = null,

    fn arm(self: *Group, space: *mm.AddressSpace, item: abi.FutexWait, bits: u32) !bool {
        const word = try Word.lock(space, item.address, false);
        defer word.unlock();
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.winner != null) return false;
        if (word.load() != item.value) return error.WouldBlock;
        const entry = &self.entries[self.used];
        entry.* = .{
            .key = Key.of(word, item.flags & abi.Futex.private != 0),
            .bits = bits,
            .group = self,
            .index = @intCast(self.used),
        };
        entry.key.retain();
        active.append(&entry.node);
        self.used += 1;
        return true;
    }

    fn park(self: *Group, space: *mm.AddressSpace, items: []const abi.FutexWait, bits: u32) !void {
        for (items) |item| if (!try self.arm(space, item, bits)) return;
        // A wake racing the next address or waiter registration leaves
        // the winner set. A consumed process signal can be spurious.
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(self);
            defer waiter.cancel();
            const done = blk: {
                const guard = lock.lock();
                defer lock.unlock(guard);
                break :blk self.winner != null;
            };
            if (done) return;
            if (time.uptimeUs() >= self.deadline) return error.TimedOut;
            try waiter.waitInterruptible(self.deadline);
        }
    }

    fn waitForOne(self: *Group, space: *mm.AddressSpace, items: []const abi.FutexWait, bits: u32) !u32 {
        const result = self.park(space, items, bits);
        // A wake already counted by another CPU wins over a late fault,
        // interrupt or timeout. Unlink the entire published prefix at once.
        const registered = self.entries[0..self.used];
        const winner = blk: {
            const guard = lock.lock();
            defer lock.unlock(guard);
            for (registered) |*entry| active.remove(&entry.node);
            break :blk self.winner;
        };
        for (registered) |*entry| entry.key.release();
        if (winner) |index| return index;
        try result;
        unreachable;
    }
};

/// A single address never needs a heap allocation.
pub fn wait(space: *mm.AddressSpace, address: u64, private: bool, expected: u32, bits: u32, deadline: u64) !void {
    if (bits == 0) return error.InvalidArgument;
    var entry: [1]Entry = undefined;
    var group = Group{ .entries = &entry, .deadline = deadline };
    var item = abi.FutexWait{ .value = expected, .address = address };
    if (private) item.flags |= abi.Futex.private;
    _ = try group.waitForOne(space, &.{item}, bits);
}

/// Wait on a validated snapshot. Large vectors live off the kernel stack.
pub fn waitVector(space: *mm.AddressSpace, items: []const abi.FutexWait, deadline: u64) !u32 {
    if (items.len == 0 or items.len > abi.FutexWait.limit) return error.InvalidArgument;
    const allocator = @import("../../mm/slab.zig").allocator();
    const entries = try allocator.alloc(Entry, items.len);
    defer allocator.free(entries);
    var group = Group{ .entries = entries, .deadline = deadline };
    return group.waitForOne(space, items, abi.Futex.any);
}

fn moveLocked(key: Key, bits: u32, count: u32, dest: ?Key, limit: u32) u32 {
    const now = time.uptimeUs();
    var woken: u32 = 0;
    var moved: u32 = 0;
    var node = active.first;
    while (node) |n| : (node = n.next) {
        if (woken >= count and moved >= limit) break;
        const entry: *Entry = @fieldParentPtr("node", n);
        if (!entry.matches(key, bits, now)) continue;
        if (woken < count) {
            entry.group.winner = entry.index;
            woken += 1;
            io_wait.notify(entry.group);
        } else {
            const next = dest.?;
            next.retain();
            entry.key.release();
            entry.key = next;
            moved += 1;
        }
    }
    return woken + moved;
}

/// Wake at most count waiters matching both the address and bit mask.
pub fn wake(space: *mm.AddressSpace, address: u64, private: bool, count: u32, bits: u32) !u32 {
    if (bits == 0) return error.InvalidArgument;
    const word = try Word.lock(space, address, false);
    defer word.unlock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    return moveLocked(Key.of(word, private), bits, count, null, 0);
}

/// Update the second word before testing its previous signed value.
/// Both addresses share the same queue lock, even if they alias.
pub fn wakeOp(space: *mm.AddressSpace, address: u64, private: bool, count: u32, address2: u64, limit: u32, op: abi.Futex.WakeOp) !u32 {
    // Pin the first key before resolving a possible CoW write to the second.
    // A private key is stable across that write. A shared key owns its frame.
    const first = blk: {
        const word = try Word.lock(space, address, false);
        defer word.unlock();
        const key = Key.of(word, private);
        key.retain();
        break :blk key;
    };
    defer first.release();
    const second = try Word.lock(space, address2, true);
    defer second.unlock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    var old = second.load();
    while (@cmpxchgStrong(u32, second.ptr, old, op.replacement(old), .acq_rel, .acquire)) |observed| old = observed;
    const woken = moveLocked(first, abi.Futex.any, count, null, 0);
    if (!op.matches(old)) return woken;
    return woken + moveLocked(Key.of(second, private), abi.Futex.any, limit, null, 0);
}

/// Pin the second key before locking the first word. Both may reside in
/// the same page and acquiring the same VM lock twice would deadlock.
pub fn requeue(space: *mm.AddressSpace, address: u64, private: bool, count: u32, address2: u64, limit: u32, compare: ?u32) !u32 {
    const dest = blk: {
        const word = try Word.lock(space, address2, false);
        defer word.unlock();
        const key = Key.of(word, private);
        key.retain();
        break :blk key;
    };
    defer dest.release();
    const word = try Word.lock(space, address, false);
    defer word.unlock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    if (compare) |value| if (word.load() != value) return error.WouldBlock;
    return moveLocked(Key.of(word, private), abi.Futex.any, count, dest, limit);
}

/// The join store and wake precede group removal. An unmapped exit word
/// is permitted, for example after a detached thread freed its own stack.
pub fn clearTid(space: *mm.AddressSpace, address: u64) void {
    const word = Word.lock(space, address, true) catch return;
    defer word.unlock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    @atomicStore(u32, word.ptr, 0, .release);
    _ = moveLocked(Key.of(word, false), abi.Futex.any, 1, null, 0);
}

const waiters: u32 = 0x8000_0000;
const owner_died: u32 = 0x4000_0000;
const tid_mask = owner_died - 1;

fn ownerExit(space: *mm.AddressSpace, tid: u32, pointer: u64, offset: i64, pending: bool) void {
    // Bit zero tags a priority-inheritance entry. PI is unsupported.
    if (pointer == 0 or pointer & 1 != 0) return;
    const address = pointer +% @as(u64, @bitCast(offset));
    const word = Word.lock(space, address, true) catch return;
    defer word.unlock();
    const guard = lock.lock();
    defer lock.unlock(guard);
    var value = word.load();
    // A pending unlock may already have cleared the owner before death.
    if (!pending or value & tid_mask != 0) {
        while (true) {
            if (value & tid_mask != tid) return;
            const replacement = (value & waiters) | owner_died;
            value = @cmpxchgStrong(u32, word.ptr, value, replacement, .acq_rel, .acquire) orelse break;
        }
        if (value & waiters == 0) return;
    }
    _ = moveLocked(Key.of(word, false), abi.Futex.any, 1, null, 0);
}

/// Walk untrusted robust_list_head links on thread exit or exec. Never
/// follow a cycle indefinitely or let a bad link prevent process cleanup.
pub fn releaseRobust(space: *mm.AddressSpace, tid: u32, address: u64) void {
    if (address == 0) return;
    const copy = @import("../../mm/usercopy.zig");
    const head = copy.readUserValue(abi.RobustListHead, space, address) catch return;
    var link = head.next;
    for (0..2048) |_| {
        const node = link & ~@as(u64, 1);
        if (node == 0 or node == address) break;
        const next = copy.readUserValue(u64, space, node) catch break;
        if (node != head.pending & ~@as(u64, 1)) ownerExit(space, tid, link, head.futex_offset, false);
        if (link == next) break;
        link = next;
    }
    ownerExit(space, tid, head.pending, head.futex_offset, true);
}

test "private futexes isolate address spaces and bitset wakes skip expired and completed waits" {
    const t = std.testing;
    var tokens: [2]u8 = .{ 1, 2 };
    const a: Key = .{ .local = .{ .space = &tokens[0], .address = 4096 } };
    const b: Key = .{ .local = .{ .space = &tokens[1], .address = 4096 } };
    var entries: [2]Entry = undefined;
    var group = Group{ .entries = &entries, .deadline = 100 };
    const e = &entries[0];
    e.* = .{ .key = a, .group = &group, .index = 0, .bits = 5 };
    entries[1] = .{ .key = b, .group = &group, .index = 1, .bits = 4 };
    try t.expect(e.matches(a, 4, 99));
    try t.expect(!e.matches(a, 2, 99));
    try t.expect(!e.matches(a, 1, 100));
    try t.expect(!e.matches(b, 1, 0));
    try t.expect(!e.matches(.{ .shared = mm.PhysAddr.fromInt(4096) }, 1, 0));
    try t.expect(entries[1].matches(b, 4, 99));
    group.winner = 1;
    try t.expect(!entries[1].matches(b, 4, 99));
    try t.expect(!e.matches(a, 1, 99));
}
