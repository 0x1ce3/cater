//! Layer 1 CPU time and runnable load for a single run queue. Its owner
//! holds the queue lock. Callers supply monotonic timestamps in microseconds.
//! Sampling a running interval never charges the same time twice.

const std = @import("std");
const Times = @import("cater_abi").native.monitor.Cpu;

/// Execution buckets distinguish positive nice user time from idle time.
pub const Mode = enum { idle, user, nice, system };

/// One counter set survives every process exit and migration on this CPU.
pub const Meter = struct {
    mode: Mode = .idle,
    since: u64 = 0,
    totals: Times = .{},
    load: Load = .{},

    /// Include the open interval without changing the accounting boundary.
    pub fn sample(self: *const Meter, now: u64) Times {
        var out = self.totals;
        const elapsed = now -| self.since;
        switch (self.mode) {
            .idle => out.idle_us +|= elapsed,
            .user => out.user_us +|= elapsed,
            .nice => out.nice_us +|= elapsed,
            .system => out.system_us +|= elapsed,
        }
        return out;
    }

    /// Close one execution interval even if the next mode is identical.
    pub fn enter(self: *Meter, mode: Mode, now: u64) void {
        self.totals = self.sample(now);
        self.since = @max(self.since, now);
        self.mode = mode;
    }

    /// Enter kernel context on the new thread or resume this CPU's idle loop.
    pub fn dispatch(self: *Meter, idle: bool, now: u64) void {
        self.enter(if (idle) .idle else .system, now);
        self.totals.switches +|= 1;
    }

    /// Split a currently running user interval after a remote priority change.
    pub fn priority(self: *Meter, positive: bool, now: u64) void {
        if (self.mode == .user or self.mode == .nice) self.enter(if (positive) .nice else .user, now);
    }

    /// Include the non-idle running entity and each thread on the ready tree.
    pub fn runnable(self: *const Meter, queued: u32) u32 {
        return queued + @as(u32, @intFromBool(self.mode != .idle));
    }
};

const unit: u64 = 1 << 32;
// Round exp(-1 / seconds) for 1, 5 and 15 minutes in unsigned Q32.
const factors = [_]u64{ 4_223_977_731, 4_280_674_573, 4_290_197_760 };

fn product(a: u64, b: u64) u64 {
    return @intCast((@as(u128, a) * b + unit / 2) >> 32);
}

fn decay(factor: u64, seconds: u64) u64 {
    var base = factor;
    var exponent = seconds;
    var acc = unit;
    while (exponent > 0) : (exponent >>= 1) {
        if (exponent & 1 != 0) acc = product(acc, base);
        if (exponent > 1) base = product(base, base);
    }
    return acc;
}

/// Additive exponential moving averages. Each timer updates its own queue
/// once a second, so the interrupt path never needs a second scheduler lock.
pub const Load = struct {
    second: u64 = 0,
    values: [3]u64 = @splat(0),

    /// Use the latest queue size for missed samples after a long pause.
    pub fn tick(self: *Load, now_us: u64, active: u32) void {
        const now = now_us / 1_000_000;
        if (now <= self.second) return;
        const target = @as(u64, active) << 32;
        for (&self.values, factors) |*value, factor| {
            const prior = decay(factor, now - self.second);
            // Move by a fraction of the distance to avoid rounding above
            // the target and to preserve constants exactly.
            const change = product(@max(target, value.*) - @min(target, value.*), unit - prior);
            if (target > value.*) value.* += change else value.* -= change;
        }
        self.second = now;
    }
};

test "CPU charging preserves wall time across reads, reprioritization and dispatch" {
    const t = std.testing;
    var m: Meter = .{};
    try t.expectEqual(2, m.runnable(2));
    m.dispatch(false, 50);
    try t.expectEqual(3, m.runnable(2));
    m.enter(.user, 60);
    try t.expectEqual(30, m.sample(90).user_us);
    m.priority(true, 100);
    m.enter(.system, 120);
    m.priority(false, 126);
    m.dispatch(false, 130);
    m.dispatch(true, 135);
    const after = m.sample(150);
    try t.expectEqual(65, after.idle_us);
    try t.expectEqual(25, after.system_us);
    try t.expectEqual(40, after.user_us);
    try t.expectEqual(20, after.nice_us);
    try t.expectEqual(3, after.switches);
    try t.expectEqual(150, after.totalUs());
}

test "load ignores duplicate ticks, decays on idle and recovers after delayed ticks" {
    const t = std.testing;
    var one: Load = .{};
    one.tick(999_999, 77);
    try t.expectEqual(0, one.values[0]);
    one.tick(1_000_000, 4);
    const first = one.values;
    try t.expect(first[0] > first[1] and first[1] > first[2] and first[2] > 0);
    one.tick(1_999_999, 0);
    try t.expectEqual(first, one.values);
    one.tick(60_000_000, 4);
    try t.expect(one.values[0] > unit * 252 / 100 and one.values[0] < unit * 254 / 100);
    var paced: Load = .{};
    for (1..61) |second| paced.tick(second * 1_000_000, 4);
    for (one.values, paced.values) |a, b| try t.expect(@max(a, b) - @min(a, b) < 256);
    one.tick(120_000_000, 0);
    for (one.values, paced.values) |low, high| try t.expect(low < high);
    one.tick(std.math.maxInt(u64), 7);
    try t.expectEqual([3]u64{ 7 * unit, 7 * unit, 7 * unit }, one.values);
}
