//! Layer 3 signal timers. The process lifecycle lock serializes schedules,
//! clock bindings and delivery. A single periodic hook runs after the
//! scheduler releases its queue. Nothing allocates or sleeps on expiry.

const std = @import("std");
const abi = @import("cater_abi").posix;
const time = @import("../core/time.zig");
const io_wait = @import("../core/sync/io_wait.zig");
const Timer = @import("../core/deadline.zig").Timer;
const proc = @import("process.zig");
const Process = proc.Process;
const Event = @import("signals.zig").Event;
const Clock = abi.usage.CpuClock;
const Counters = @import("../core/sched/runtime.zig").Counters;
const lock = proc.lifecycleLock;
const legacy_signals = [_]u32{ abi.SIGALRM, abi.SIGVTALRM, abi.SIGPROF };
const capacity = 16;

// Only transitions under the lifecycle lock change this count. The tick
// fast path avoids taking that lock while nobody needs notifications.
var active_owners: std.atomic.Value(u32) = .init(0);

const Target = struct {
    sig: u32 = 0,
    tid: u32 = 0,
    value: u64 = 0,

    fn init(event: abi.SigEvent) !Target {
        if (event.notify == abi.SIGEV_NONE) return .{};
        if (event.notify != abi.SIGEV_SIGNAL and event.notify != abi.SIGEV_THREAD_ID) return error.InvalidArgument;
        if (event.signo < 1 or event.signo > abi.SIGRTMAX) return error.InvalidArgument;
        const directed = event.notify == abi.SIGEV_THREAD_ID;
        if (directed and event.tid <= 0) return error.InvalidArgument;
        return .{
            .sig = @intCast(event.signo),
            .tid = if (directed) @intCast(event.tid) else 0,
            .value = event.value,
        };
    }
};

const Slot = struct {
    id: u32 = 0,
    creating: bool = false,
    clock: ?Clock = null,
    realtime: bool = false,
    target: Target = .{},
    schedule: Timer = .{},
    overrun: u32 = 0,

    fn cancel(self: *Slot, owner: *Process) void {
        if (self.target.sig != 0) {
            const queue = if (self.target.tid == 0)
                &owner.signals.queue
            else if (owner.findTaskLocked(self.target.tid)) |task|
                &task.signals.queue
            else
                null;
            if (queue) |q| q.discardTimer(self.target.sig, self.id);
        }
        self.* = .{};
    }

    fn expire(self: *Slot, owner: *Process, now: u64) void {
        const n = self.schedule.expired(now);
        if (n == 0 or self.target.sig == 0) return;
        const task = if (self.target.tid == 0) null else owner.findTaskLocked(self.target.tid) orelse {
            self.schedule = .{};
            return;
        };
        const queue = if (task) |t| &t.signals.queue else &owner.signals.queue;
        switch (queue.mergeTimer(self.target.sig, self.id, n)) {
            .held => return,
            .merged => {},
            .absent => {
                const event = Event.timer(self.target.sig, self.id, self.target.value, n - 1);
                proc.signal.timerLocked(owner, task, event) catch return;
            },
        }
        self.schedule.consume(n);
    }
};

/// A process starts without armed timers. IDs advance independently of
/// slot reuse so delayed syscalls cannot address a replacement by mistake.
pub const Table = struct {
    legacy: [3]Timer = @splat(.{}),
    slots: [capacity]Slot = @splat(.{}),
    sleepers: std.DoublyLinkedList = .{},
    next_id: u32 = 1,
    tracked: bool = false,
    cpu_warning: ?u64 = null,

    /// Include unpublished reservations while a creator copies the ID.
    pub fn reservedCount(self: *const Table) usize {
        var count: usize = 0;
        for (&self.slots) |*slot| {
            if (slot.id != 0) count += 1;
        }
        return count;
    }

    fn find(self: *Table, id: u32) ?*Slot {
        if (id == 0) return null;
        for (&self.slots) |*slot| if (slot.id == id) return slot;
        return null;
    }

    fn lookup(self: *Table, id: u32) ?*Slot {
        const slot = self.find(id) orelse return null;
        return if (slot.creating) null else slot;
    }

    fn reserve(self: *Table) error{WouldBlock}!*Slot {
        for (&self.slots) |*slot| {
            if (slot.id != 0) continue;
            while (true) {
                const id = self.next_id;
                self.next_id = if (id == std.math.maxInt(i32)) 1 else id + 1;
                if (self.find(id) != null) continue;
                slot.id = id;
                return slot;
            }
        }
        return error.WouldBlock;
    }

    fn armed(self: *const Table) bool {
        if (self.cpu_warning != null or self.sleepers.first != null) return true;
        for (&self.legacy) |*schedule| if (schedule.next_ns != null) return true;
        for (&self.slots) |*slot| if (slot.target.sig != 0 and slot.schedule.next_ns != null) return true;
        return false;
    }

    fn track(self: *Table) void {
        const active = self.armed();
        if (active == self.tracked) return;
        self.tracked = active;
        if (active) {
            _ = active_owners.fetchAdd(1, .release);
        } else {
            const count = active_owners.fetchSub(1, .release);
            std.debug.assert(count > 0);
        }
    }

    /// Record the actual delivery, including a successful signalfd copy.
    pub fn delivered(self: *Table, event: Event) void {
        if (event.code != abi.SI_TIMER) return;
        if (self.find(@truncate(event.sender))) |slot| slot.overrun = @truncate(event.sender >> 32);
    }
};

// Reuse a process sample across all of its timers on a single pass.
const Sample = struct {
    elapsed: u64,
    cpu: ?Counters = null,

    fn now() Sample {
        return .{ .elapsed = time.uptimeUs() *| 1000 };
    }

    fn process(self: *Sample, owner: *Process, user_only: bool) u64 {
        if (self.cpu == null) self.cpu = proc.accounting.ownLocked(owner).cpu;
        const cpu = self.cpu.?;
        return (if (user_only) cpu.user_us else cpu.cpuUs()) *| 1000;
    }

    fn read(self: *Sample, owner: *Process, source: ?Clock) ?u64 {
        const clock = source orelse return self.elapsed;
        if (!clock.thread and clock.id == owner.pid) return self.process(owner, clock.user_only);
        const us = proc.accounting.cpuMicrosLocked(owner, clock) catch return null;
        return us *| 1000;
    }

    fn legacy(self: *Sample, owner: *Process, which: usize) u64 {
        return if (which == abi.ITIMER_REAL) self.elapsed else self.process(owner, which == abi.ITIMER_VIRTUAL);
    }
};

// Dispatch at most one notification per due timer. A long-delayed tick
// never loops over missed periods.
fn serviceLegacy(owner: *Process, which: usize, now: u64) void {
    const schedule = &owner.timers.legacy[which];
    const count = schedule.expired(now);
    if (count == 0) return;
    schedule.consume(count);
    proc.signal.timerLocked(owner, null, .{ .sig = legacy_signals[which], .code = 128 }) catch unreachable;
}

/// A finite budget uses the same tick and aggregate process sample as
/// CPU timers. Infinite ceilings add no work to otherwise idle ticks.
pub fn cpuLimitLocked(owner: *Process) void {
    const soft = owner.limits.cpu.current();
    owner.timers.cpu_warning = if (soft == abi.RLIM_INFINITY) null else soft;
    owner.timers.track();
}

fn budgetSignal(threshold: *?u64, hard: u64, seconds: u64) ?u32 {
    const warning = threshold.* orelse return null;
    if (seconds >= hard) {
        threshold.* = null;
        return abi.SIGKILL;
    }
    if (seconds < warning) return null;
    threshold.* = seconds + 1;
    return abi.SIGXCPU;
}

fn serviceBudget(owner: *Process, sample: *Sample) void {
    if (owner.timers.cpu_warning == null) return;
    const seconds = sample.process(owner, false) / std.time.ns_per_s;
    const sig = budgetSignal(&owner.timers.cpu_warning, owner.limits.cpu.hard, seconds) orelse return;
    proc.signal.timerLocked(owner, null, .{ .sig = sig, .code = 128 }) catch unreachable;
}

/// One CPU supplies the shared tick after dropping its scheduler lock.
pub fn onTick() void {
    if (active_owners.load(.acquire) == 0) return;
    const guard = lock().lock();
    defer lock().unlock(guard);
    const wall = Sample.now();
    for (proc.tableLocked()) |entry| {
        const owner = entry orelse continue;
        const table = &owner.timers;
        if (!table.tracked) continue;
        var sample = wall;
        serviceBudget(owner, &sample);
        var node = table.sleepers.first;
        while (node) |entry_node| : (node = entry_node.next) {
            const wait: *CpuSleep = @fieldParentPtr("node", entry_node);
            if (wait.state == .waiting and wait.check(owner) == 0) io_wait.notify(wait);
        }
        for (&table.legacy, 0..) |*schedule, i| {
            if (schedule.next_ns != null) serviceLegacy(owner, i, sample.legacy(owner, i));
        }
        for (&table.slots) |*slot| {
            if (slot.schedule.next_ns == null or slot.target.sig == 0) continue;
            const now = sample.read(owner, slot.clock) orelse {
                slot.schedule = .{};
                continue;
            };
            slot.expire(owner, now);
        }
        table.track();
    }
}

const CpuSleep = struct {
    node: std.DoublyLinkedList.Node = .{},
    clock: Clock,
    deadline: u64,
    state: enum { waiting, expired, gone } = .waiting,

    // Latch completion so a later reap cannot turn a reached deadline
    // into a bad clock before the waiter gets scheduled.
    fn check(self: *CpuSleep, owner: *Process) u64 {
        if (self.state != .waiting) return 0;
        const now = proc.accounting.cpuMicrosLocked(owner, self.clock) catch {
            self.state = .gone;
            return 0;
        };
        if (now >= self.deadline) {
            self.state = .expired;
            return 0;
        }
        if (!self.clock.thread and self.clock.id != owner.pid and proc.findLocked(self.clock.id).?.state != .running) {
            self.state = .gone;
            return 0;
        }
        return self.deadline - now;
    }
};

/// Wait for CPU consumption without running a polling thread that charges
/// its own clock. A task cannot sleep on its own per-thread CPU clock.
pub fn sleepCpu(owner: *Process, raw: u32, absolute: bool, us: u64, remaining: *u64) !void {
    var wait: CpuSleep = undefined;
    {
        const guard = lock().lock();
        defer lock().unlock(guard);
        const clock = try bindClock(owner, raw) orelse return error.InvalidArgument;
        if (clock.thread and clock.id == proc.currentTask().tid) return error.InvalidArgument;
        const now = try proc.accounting.cpuMicrosLocked(owner, clock);
        const deadline = if (absolute) us else now +| us;
        if (deadline <= now) return;
        wait = .{ .clock = clock, .deadline = deadline };
        owner.timers.sleepers.append(&wait.node);
        owner.timers.track();
    }
    defer {
        const guard = lock().lock();
        owner.timers.sleepers.remove(&wait.node);
        owner.timers.track();
        lock().unlock(guard);
    }
    var interrupted = false;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&wait);
        defer waiter.cancel();
        {
            const guard = lock().lock();
            defer lock().unlock(guard);
            remaining.* = wait.check(owner);
            if (wait.state == .expired) return;
            if (wait.state == .gone) return error.InvalidArgument;
            if (interrupted) return error.Interrupted;
        }
        waiter.waitInterruptible(std.math.maxInt(u64)) catch {
            waiter.cancel();
            interrupted = !proc.signal.resumeTimedWait(owner);
        };
    }
}

/// Retire bound clocks and recipients before a joiner sees the TID clear.
/// Keep the ID valid so another task can inspect and delete the timer.
pub fn threadExitLocked(owner: *Process, tid: u32) void {
    for (&owner.timers.slots) |*slot| {
        if (slot.schedule.next_ns == null) continue;
        const bound = if (slot.clock) |clock| clock.thread and clock.id == tid else false;
        if (bound or slot.target.tid == tid) slot.schedule = .{};
    }
    owner.timers.track();
}

/// Successful exec preserves the three legacy timers. No POSIX timer or
/// outstanding SI_TIMER notification belongs to the replacement program.
pub fn execLocked(owner: *Process) void {
    for (&owner.timers.slots) |*slot| {
        if (slot.id != 0) slot.cancel(owner);
    }
    owner.timers.track();
}

/// Stop all tick work when the last member leaves the process.
pub fn exitLocked(owner: *Process) void {
    owner.timers.cpu_warning = null;
    owner.timers.legacy = @splat(.{});
    execLocked(owner);
}

fn toSpec(tv: abi.Timeval) !abi.Timespec {
    _ = try tv.toMicros();
    return .{ .tv_sec = tv.tv_sec, .tv_nsec = tv.tv_usec * 1000 };
}

fn toVal(ts: abi.Timespec) abi.Timeval {
    return .fromMicros(ts.waitMicros() catch unreachable);
}

/// Query or exchange one process interval. A present all-zero value
/// disarms the timer. The result always describes the previous schedule.
pub fn interval(owner: *Process, which: u32, update: ?abi.ItimerVal) !abi.ItimerVal {
    if (which >= legacy_signals.len) return error.InvalidArgument;
    const spec = if (update) |u| abi.ItimerSpec{
        .value = try toSpec(u.value),
        .interval = try toSpec(u.interval),
    } else null;
    const guard = lock().lock();
    defer lock().unlock(guard);
    var sample = Sample.now();
    const now = sample.legacy(owner, which);
    const timer = &owner.timers.legacy[which];
    serviceLegacy(owner, which, now);
    const old = timer.current(now);
    if (spec) |next| timer.* = try Timer.arm(next, false, now);
    owner.timers.track();
    return .{ .value = toVal(old.value), .interval = toVal(old.interval) };
}

fn bindClock(owner: *Process, raw: u32) !?Clock {
    switch (raw) {
        abi.CLOCK_REALTIME, abi.CLOCK_MONOTONIC, abi.CLOCK_BOOTTIME => return null,
        else => {},
    }
    var clock = try Clock.decode(raw);
    if (clock.id == 0) clock.id = if (clock.thread) proc.currentTask().tid else owner.pid;
    _ = try proc.accounting.cpuMicrosLocked(owner, clock);
    return clock;
}

/// Hold an unpublished slot across the ID copy. Other threads cannot
/// operate on it until the caller has a usable ID. Failed copies release it.
pub fn create(owner: *Process, raw: u32, event: ?abi.SigEvent, context: anytype, comptime publish: anytype) !void {
    const slot = blk: {
        const guard = lock().lock();
        defer lock().unlock(guard);
        const clock = try bindClock(owner, raw);
        const target = try Target.init(event orelse .{});
        if (target.tid != 0 and owner.findTaskLocked(target.tid) == null) return error.InvalidArgument;
        try proc.resources.checkPendingLocked(owner);
        const slot = try owner.timers.reserve();
        slot.creating = true;
        slot.clock = clock;
        slot.realtime = raw == abi.CLOCK_REALTIME;
        slot.target = target;
        if (event == null) slot.target.value = slot.id;
        break :blk slot;
    };
    // The creator remains a live task, so neither exec nor final exit can
    // destroy its table before this transaction finishes.
    const result = publish(context, slot.id);
    const guard = lock().lock();
    defer lock().unlock(guard);
    result catch |err| {
        slot.* = .{};
        return err;
    };
    slot.creating = false;
}

/// Query or replace a POSIX schedule. An absolute expiration in the past
/// is made visible immediately, including all elapsed periodic intervals.
pub fn configure(owner: *Process, id: u32, update: ?abi.ItimerSpec, absolute: bool) !abi.ItimerSpec {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const slot = owner.timers.lookup(id) orelse return error.InvalidArgument;
    var sample = Sample.now();
    if (slot.target.tid != 0 and owner.findTaskLocked(slot.target.tid) == null) {
        if (update != null) return error.InvalidArgument;
        return .{};
    }
    const now = sample.read(owner, slot.clock) orelse {
        slot.schedule = .{};
        owner.timers.track();
        if (update != null) return error.InvalidArgument;
        return .{};
    };
    const origin = if (slot.realtime) time.epochUs() *| 1000 else 0;
    const replacement = if (update) |spec| try Timer.armAt(spec, absolute, now, origin) else null;
    slot.expire(owner, now);
    const old = slot.schedule.current(now);
    if (replacement) |next| {
        slot.schedule = next;
        slot.expire(owner, now);
    }
    owner.timers.track();
    return old;
}

/// Return additional expirations in the last delivered notification.
pub fn overrun(owner: *Process, id: u32) !u32 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const slot = owner.timers.lookup(id) orelse return error.InvalidArgument;
    return slot.overrun;
}

/// Delete by ID and withdraw only this timer's pending notification.
pub fn remove(owner: *Process, id: u32) !void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const slot = owner.timers.lookup(id) orelse return error.InvalidArgument;
    slot.cancel(owner);
    owner.timers.track();
    proc.signal.refreshLocked(owner);
}

test "timer allocation hides reservations and avoids stale or wrapped IDs" {
    const t = std.testing;
    var table = Table{};
    const first = try table.reserve();
    first.creating = true;
    try t.expect(table.lookup(first.id) == null);
    first.creating = false;
    try t.expect(table.lookup(first.id).? == first);
    table.next_id = std.math.maxInt(i32);
    const last = try table.reserve();
    try t.expectEqual(std.math.maxInt(i32), last.id);
    const wrapped = try table.reserve();
    try t.expectEqual(2, wrapped.id);
    for (3..capacity) |_| _ = try table.reserve();
    try t.expectError(error.WouldBlock, table.reserve());
    const stale = wrapped.id;
    wrapped.* = .{};
    const replacement = try table.reserve();
    try t.expect(replacement.id != stale and table.lookup(stale) == null);
    table.delivered(.timer(abi.SIGALRM, stale, 0, 10));
    try t.expectEqual(0, replacement.overrun);
    table.delivered(.timer(abi.SIGALRM, replacement.id, 0, 3));
    try t.expectEqual(3, replacement.overrun);
}

test "notification validation, inactive schedules and microsecond normalization" {
    const t = std.testing;
    try t.expectError(error.InvalidArgument, Target.init(.{ .notify = 2 }));
    try t.expectError(error.InvalidArgument, Target.init(.{ .notify = abi.SIGEV_THREAD_ID }));
    try t.expectError(error.InvalidArgument, Target.init(.{ .signo = 65 }));
    try t.expectEqual(Target{}, try Target.init(.{ .notify = abi.SIGEV_NONE, .signo = -1 }));
    const valid = try Target.init(.{ .notify = abi.SIGEV_THREAD_ID, .signo = 38, .tid = 17, .value = 92 });
    try t.expectEqual(Target{ .sig = 38, .tid = 17, .value = 92 }, valid);
    var table = Table{};
    const slot = try table.reserve();
    slot.schedule = try Timer.arm(.{ .value = .{ .tv_nsec = 1 } }, false, 0);
    try t.expect(!table.armed());
    slot.target = valid;
    try t.expect(table.armed());
    try t.expectError(error.InvalidArgument, toSpec(.{ .tv_usec = 1_000_000 }));
    const from = abi.Timeval{ .tv_sec = 1, .tv_usec = 123456 };
    try t.expectEqual(from, toVal(try toSpec(from)));
}

test "CPU limits warn at most once per consumed second and kill first at the hard ceiling" {
    const t = std.testing;
    var next: ?u64 = 2;
    try t.expect(budgetSignal(&next, 6, 1) == null);
    try t.expectEqual(abi.SIGXCPU, budgetSignal(&next, 6, 2).?);
    try t.expect(budgetSignal(&next, 6, 2) == null);
    try t.expectEqual(abi.SIGXCPU, budgetSignal(&next, 6, 4).?);
    try t.expectEqual(5, next.?);
    try t.expectEqual(abi.SIGKILL, budgetSignal(&next, 6, 6).?);
    try t.expect(next == null);
    next = 0;
    try t.expectEqual(abi.SIGKILL, budgetSignal(&next, 0, 0).?);
}
