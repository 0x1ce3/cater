//! Layer 0 monitoring wire records. Times use microseconds and memory uses
//! bytes. Readers own each snapshot and must compare CPU rows by ID.

const std = @import("std");

/// Upper bound on CPU rows returned in a single monitor call.
pub const cpu_capacity: usize = 64;

/// Scheduler load multiplied by this factor matches Linux sysinfo.
pub const load_scale: u64 = 1 << 16;

/// Time buckets are disjoint. Nice time includes only positive nice levels.
pub const Cpu = extern struct {
    user_us: u64 = 0,
    nice_us: u64 = 0,
    system_us: u64 = 0,
    idle_us: u64 = 0,
    switches: u64 = 0,
    ticks: u64 = 0,
    ipis: u64 = 0,
    external: u64 = 0,
    id: u32 = 0,
    runnable: u32 = 0,

    /// Elapsed time across all execution modes.
    pub fn totalUs(self: Cpu) u64 {
        return self.user_us +| self.nice_us +| self.system_us +| self.idle_us;
    }

    /// Fold one online CPU into a whole-machine record.
    pub fn add(self: *Cpu, other: Cpu) void {
        self.user_us +|= other.user_us;
        self.nice_us +|= other.nice_us;
        self.system_us +|= other.system_us;
        self.idle_us +|= other.idle_us;
        self.switches +|= other.switches;
        self.ticks +|= other.ticks;
        self.ipis +|= other.ipis;
        self.external +|= other.external;
        self.runnable +|= other.runnable;
    }

    /// Compute elapsed counters and retain the latest instantaneous depth.
    pub fn delta(self: Cpu, before: Cpu) Cpu {
        return .{
            .user_us = self.user_us -| before.user_us,
            .nice_us = self.nice_us -| before.nice_us,
            .system_us = self.system_us -| before.system_us,
            .idle_us = self.idle_us -| before.idle_us,
            .switches = self.switches -| before.switches,
            .ticks = self.ticks -| before.ticks,
            .ipis = self.ipis -| before.ipis,
            .external = self.external -| before.external,
            .id = self.id,
            .runnable = self.runnable,
        };
    }
};

/// System totals and load averages across all online CPUs. The aggregate
/// includes all CPUs even when the user provides a shorter CPU array.
pub const System = extern struct {
    cpu: Cpu = .{},
    uptime_us: u64 = 0,
    total_bytes: u64 = 0,
    free_bytes: u64 = 0,
    loads: [3]u64 = @splat(0),
    created: u64 = 0,
    last_tid: u32 = 0,
    tasks: u32 = 0,
    processes: u32 = 0,
    online: u32 = 0,
    slab_bytes: u64 = 0,
    cached_bytes: u64 = 0,
};

test "system ABI has stable offsets and independent CPU counters" {
    const t = std.testing;
    try t.expectEqual(72, @sizeOf(Cpu));
    try t.expectEqual(160, @sizeOf(System));
    try t.expectEqual(96, @offsetOf(System, "loads"));
    try t.expectEqual(136, @offsetOf(System, "processes"));
    const a = Cpu{ .id = 2, .idle_us = 91, .system_us = 9, .runnable = 2 };
    const b = Cpu{ .id = 5, .user_us = 60, .nice_us = 40, .runnable = 1 };
    var sum: Cpu = .{};
    sum.add(a);
    sum.add(b);
    try t.expectEqual(3, sum.runnable);
    try t.expectEqual(200, sum.totalUs());
    try t.expectEqual(100, sum.delta(b).totalUs());
    try t.expectEqual(0, a.delta(sum).totalUs());
    try t.expectEqual(2, a.delta(sum).id);
}
