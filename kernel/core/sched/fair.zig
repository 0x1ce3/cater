//! Layer 1 weighted CPU service for non-real-time threads. The owning
//! rank-6 queue serializes every operation. Ready nodes are intrusive.
//! Nothing in a dispatch path allocates memory or touches a user pointer.

const std = @import("std");

/// CPU service classes. Background work yields to normal wakeups.
pub const Class = enum { normal, batch, idle };

/// A running thread accumulates virtual microseconds at a rate inversely
/// proportional to its weight. The maximum normal slice is 50 ms at 100 Hz.
pub const Settings = struct {
    class: Class = .normal,
    nice: i8 = 0,
    reset_on_fork: bool = false,

    /// Drop the reset flag itself when inheriting the restricted values.
    pub fn child(self: Settings) Settings {
        var value = self;
        if (self.reset_on_fork) {
            value.nice = @max(self.nice, 0);
            value.reset_on_fork = false;
        }
        return value;
    }

    /// A null current class denotes the per-CPU halt thread. Background
    /// wakeups can wait for a slice boundary on a busy CPU.
    pub fn requestsDispatch(self: Settings, current: ?Class) bool {
        return current == null or current == .idle or self.class == .normal;
    }

    /// Shorter slices bound latency when a low-weight task gets its turn.
    pub fn ticks(self: Settings) u32 {
        if (self.class == .idle) return 1;
        if (self.nice <= 0) return 5;
        return 5 - @as(u32, @intCast(self.nice + 4)) / 5;
    }

    /// Idle work receives less service than even the lowest normal weight.
    pub fn cost(self: Settings, us: u64) u64 {
        const rate: u64 = if (self.class == .idle) 128 * unit else rates[@intCast(self.nice + 20)];
        return (us *| rate +| (unit - 1)) / unit;
    }
};

// Adjacent nice levels differ by a factor of 1.25. Integer arithmetic
// keeps the scheduler independent of floating-point register state.
const unit = 1024;
const rates = blk: {
    var scaled: [40]u32 = undefined;
    scaled[20] = unit;
    for (21..40) |i| scaled[i] = (scaled[i - 1] * 5 + 2) / 4;
    for (0..20) |i| scaled[19 - i] = (scaled[20 - i] * 4 + 2) / 5;
    break :blk scaled;
};

const Key = struct {
    service: u64,
    sequence: u64,

    fn compare(a: Key, b: Key) std.math.Order {
        if (a.service != b.service) return std.math.order(a.service, b.service);
        return std.math.order(a.sequence, b.sequence);
    }
};
const Tree = std.Treap(Key, Key.compare);

/// A ready entity never accumulates service until selected for execution.
pub const Entity = struct {
    settings: Settings = .{},
    service: u64 = 0,
    since: u64 = 0,
    node: Tree.Node = undefined,

    /// Close the running interval before a tick, switch or weight change.
    pub fn account(self: *Entity, now: u64) void {
        self.service +|= self.settings.cost(now -| self.since);
        self.since = @max(self.since, now);
    }
};

/// A queue's floor advances monotonically. Equal service is FIFO.
/// A migration carries only excess service over the source floor.
pub const Queue = struct {
    tree: Tree = .{},
    queued: u32 = 0,
    floor: u64 = 0,
    sequence: u64 = 0,

    /// Whether this CPU has another runnable thread.
    pub fn ready(self: *const Queue) bool {
        return self.tree.root != null;
    }

    /// Advance while the running entity is still absent from the tree.
    pub fn account(self: *Queue, current: *Entity, now: u64) void {
        current.account(now);
        const first = if (self.tree.getMin()) |node| @min(node.key.service, current.service) else current.service;
        self.floor = @max(self.floor, first);
    }

    /// Enqueue a waking or preempted task. Time asleep earns no credit.
    pub fn put(self: *Queue, entity: *Entity) void {
        entity.service = @max(entity.service, self.floor);
        self.sequence +%= 1;
        var entry = self.tree.getEntryFor(.{ .service = entity.service, .sequence = self.sequence });
        std.debug.assert(entry.node == null);
        entry.set(&entity.node);
        self.queued += 1;
    }

    /// Detach a running entity's key from the local virtual clock.
    pub fn detach(self: *Queue, entity: *Entity) void {
        entity.service -|= self.floor;
    }

    /// Publish newly created and migrated entities in this clock domain.
    pub fn admit(self: *Queue, entity: *Entity) void {
        entity.service +|= self.floor;
        self.put(entity);
    }

    /// A voluntary yield lets one peer run even when the caller has used
    /// less service. Timer preemption keeps all runnable entities eligible.
    pub fn select(self: *Queue, requeue: ?*Entity, voluntary: bool) ?*Entity {
        if (requeue) |current| {
            if (voluntary) {
                if (self.take()) |peer| {
                    self.put(current);
                    return peer;
                }
                return current;
            }
            self.put(current);
        }
        return self.take();
    }

    /// Remove the entity with least weighted CPU service.
    pub fn take(self: *Queue) ?*Entity {
        const first = self.tree.getMin() orelse return null;
        var entry = self.tree.getEntryForExisting(first);
        entry.set(null);
        self.queued -= 1;
        return @fieldParentPtr("node", first);
    }
};

test "equal service is FIFO and a sleeper cannot run on banked credit" {
    var a: Entity = .{};
    var b: Entity = .{};
    var c: Entity = .{};
    var queue: Queue = .{};
    queue.put(&a);
    queue.put(&b);
    queue.put(&c);
    try std.testing.expect(queue.take() == &a);
    queue.account(&a, 70);
    queue.put(&a);
    try std.testing.expect(queue.take() == &b);
    try std.testing.expect(queue.take() == &c);
    try std.testing.expect(queue.take() == &a);
    queue.account(&a, 120);
    queue.put(&b);
    try std.testing.expectEqual(120, b.service);
    try std.testing.expect(queue.take() == &b);
    try std.testing.expect(!queue.ready());
}

test "migrating to another CPU preserves relative excess and ignores time spent off CPU" {
    var a: Entity = .{ .service = 810 };
    var src: Queue = .{ .floor = 760 };
    var dst: Queue = .{ .floor = 50 };
    src.detach(&a);
    dst.admit(&a);
    try std.testing.expectEqual(100, a.service);
    try std.testing.expect(dst.take() == &a);
    a.since = 100_000;
    dst.account(&a, 100_001);
    try std.testing.expectEqual(101, a.service);
    dst.account(&a, 99_999);
    try std.testing.expectEqual(101, a.service);
    try std.testing.expectEqual(101, dst.floor);
}

test "nice levels divide CPU time proportionally while idle work makes progress" {
    var queue: Queue = .{};
    var group = [_]Entity{
        .{}, .{ .settings = .{ .nice = 5 } }, .{ .settings = .{ .class = .idle } },
    };
    for (&group) |*entity| queue.admit(entity);
    var now: u64 = 0;
    var spent: [3]u64 = @splat(0);
    for (0..1000) |_| {
        const chosen = queue.take().?;
        chosen.since = now;
        const slice: u64 = chosen.settings.ticks() * 10000;
        for (&group, 0..) |*entity, i| {
            if (chosen == entity) spent[i] += slice;
        }
        now += slice;
        queue.account(chosen, now);
        queue.put(chosen);
    }
    try std.testing.expect(spent[0] * 10 > spent[1] * 29 and spent[0] * 10 < spent[1] * 32);
    try std.testing.expect(spent[2] > 0 and spent[2] * 100 < spent[0]);
    try std.testing.expectEqual(now, spent[0] + spent[1] + spent[2]);
}

test "weights, slice bounds, saturation and reset on fork" {
    var last: u64 = 0;
    for (0..40) |i| {
        const cfg = Settings{ .nice = @as(i8, @intCast(i)) - 20 };
        try std.testing.expect(cfg.cost(1_000_000) > last);
        try std.testing.expect(cfg.ticks() >= 1 and cfg.ticks() <= 5);
        last = cfg.cost(1_000_000);
    }
    var boosted = Settings{ .nice = -5, .class = .batch };
    try std.testing.expectEqual(boosted, boosted.child());
    boosted.reset_on_fork = true;
    try std.testing.expectEqual(Settings{ .class = .batch }, boosted.child());
    var entity = Entity{ .service = std.math.maxInt(u64) - 1 };
    entity.account(5);
    try std.testing.expectEqual(std.math.maxInt(u64), entity.service);
}

test "explicit yield lets a peer run without erasing earlier service" {
    var queue: Queue = .{};
    var caller: Entity = .{ .service = 10 };
    var peer: Entity = .{ .service = 80 };
    try std.testing.expect(queue.select(&caller, true) == &caller);
    try std.testing.expect(!queue.ready());
    queue.put(&peer);
    try std.testing.expect(queue.select(&caller, false) == &caller);
    try std.testing.expect(queue.select(&caller, true) == &peer);
    try std.testing.expect(queue.select(&peer, false) == &caller);
    try std.testing.expect(queue.select(null, false) == &peer);
    try std.testing.expect(queue.select(null, false) == null);
    try std.testing.expectEqual(10, caller.service);
    try std.testing.expectEqual(80, peer.service);
}

test "background wakeups notify halted CPUs and defer to active work" {
    for ([_]Class{ .normal, .batch, .idle }) |class| {
        const incoming = Settings{ .class = class };
        try std.testing.expect(incoming.requestsDispatch(null));
        try std.testing.expect(incoming.requestsDispatch(.idle));
        try std.testing.expectEqual(class == .normal, incoming.requestsDispatch(.batch));
        try std.testing.expectEqual(class == .normal, incoming.requestsDispatch(.normal));
    }
}

test "change of weight charges only future CPU time at the new rate" {
    var queue: Queue = .{};
    var t: Entity = .{ .since = 100 };
    queue.account(&t, 120);
    t.settings = .{ .class = .idle };
    queue.account(&t, 130);
    try std.testing.expectEqual(20 + 10 * 128, t.service);
    try std.testing.expectEqual(t.service, queue.floor);
}

test "ready depth excludes the running entity and survives yield and migration" {
    const t = std.testing;
    var a: Entity = .{};
    var b: Entity = .{};
    var src: Queue = .{};
    var dst: Queue = .{};
    src.admit(&a);
    try t.expectEqual(1, src.queued);
    try t.expect(src.select(null, false) == &a);
    try t.expect(src.select(&a, true) == &a);
    try t.expectEqual(0, src.queued);
    src.put(&b);
    try t.expect(src.select(&a, true) == &b);
    try t.expectEqual(1, src.queued);
    src.detach(&b);
    dst.admit(&b);
    try t.expectEqual(1, dst.queued);
    try t.expect(src.take() == &a and dst.take() == &b);
    try t.expectEqual(0, src.queued + dst.queued);
}
