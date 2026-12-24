//! Layer 1 per-CPU preemptive weighted kernel thread scheduler and SMP coordinator.
//!
//! Each online CPU owns an independent `RunQueue` protected by a rank-6
//! `IrqSpinLock` plus a dedicated `idle` thread executing `hal.Cpu.halt()`.
//! Context switches hold the local `RunQueue.lock` across `hal.Context.switchContext`
//! and release it in `finishSwitchLockOnly()`, restoring each thread's own
//! pre-switch interrupt state to prevent IRQ-state leakage across traps and threads.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const percpu = @import("../percpu.zig");
const time = @import("../time.zig");
const log = @import("../diagnostics/log.zig");
const spinlock = @import("../sync/spinlock.zig");
const fair = @import("fair.zig");
const Meter = @import("meter.zig").Meter;
const monitor = @import("cater_abi").native.monitor;
const masks = @import("cpu_set.zig");
const thread_mod = @import("thread.zig");
const resources = @import("resources.zig");
const addr = @import("../../lib/addr.zig");
const boot_info = @import("../../boot/boot_info.zig");

/// Scheduler control block shared with thread owners.
pub const Thread = thread_mod.Thread;
/// Bootstrap signature for kernel threads.
pub const EntryFn = thread_mod.EntryFn;

const RunQueue = struct {
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.scheduler_rq),
    ready: fair.Queue = .{},
    meter: Meter = .{},
    sleep_list: std.DoublyLinkedList = .{},
    /// Ticket held across `switchContext` and released by the incoming thread.
    active_ticket: u32 = 0,
    /// Outgoing thread whose `on_cpu` flag is cleared after `switchContext` leaves its stack.
    switched_out_thread: ?*Thread = null,
    // Only the source queue writes this field. A migrating thread is
    // runnable but stays off both lists until its old stack is inactive.
    transfer_cpu: ?u32 = null,
};

var run_queues: [percpu.max_cpus]RunQueue align(64) = @splat(.{});
// First publication and final retirement only. Migration moves an
// existing task and must leave both machine-wide counts alone.
var created_threads: std.atomic.Value(u64) = .init(0);
var live_threads: std.atomic.Value(u32) = .init(0);
var rr_cpu_cursor: std.atomic.Value(u32) = .init(0);
var panic_halt_peers: std.atomic.Value(bool) = .init(false);
var ap_boot_contexts: [percpu.max_cpus]hal.cpu_types.SecondaryBootContext = undefined;

// The VMAR retains these mappings for the lifetime of each online CPU.
fn mapCpuStack() !addr.VirtAddr {
    return resources.get().map_stack(thread_mod.cpu_stack_size, thread_mod.stack_guard_size);
}

/// Publish the boot bindings before starting any secondary CPU.
pub fn initBsp(binding: *const resources.Services) !void {
    resources.install(binding);
    try initCurrentCpu();
}

/// Return the aligned upper bound while local interrupts are masked.
pub fn irqStackTop() usize {
    const base = percpu.current().irq_stack_base;
    std.debug.assert(!base.isNull());
    return @intCast(base.add(thread_mod.cpu_stack_size).value);
}

/// Initialize the guarded interrupt stack and idle thread before IRQs.
fn initCurrentCpu() !void {
    const cpu = percpu.current();
    cpu.irq_stack_base = try mapCpuStack();
    const idle = try Thread.createIdle(resources.get().allocator, cpu.cpu_id);
    cpu.idle_thread = @ptrCast(idle);
    cpu.current_thread = @ptrCast(idle);
}

/// Returns the currently executing `*Thread` on the calling CPU.
pub inline fn currentThread() *Thread {
    const ptr = percpu.current().current_thread orelse @panic("scheduler not initialized on CPU");
    return @ptrCast(@alignCast(ptr));
}

const Owner = struct {
    id: u32,
    rq: *RunQueue,
    guard: spinlock.IrqGuard,

    fn unlock(self: Owner) void {
        self.rq.lock.unlock(self.guard);
    }
};

// A migration publishes the new owner while the old queue is locked.
// A reader that raced the handoff cannot inspect a stale queue.
fn lockOwner(t: *Thread) Owner {
    while (true) {
        const id = t.home_cpu.load(.acquire);
        const rq = &run_queues[id];
        const guard = rq.lock.lock();
        if (t.home_cpu.load(.acquire) == id) return .{ .id = id, .rq = rq, .guard = guard };
        rq.lock.unlock(guard);
    }
}

/// Observe a retained thread, including a running interval on another hart.
pub fn usage(t: *Thread) @import("runtime.zig").Counters {
    const owner = lockOwner(t);
    defer owner.unlock();
    return t.runtime.snapshot(time.uptimeUs());
}

/// Last assigned queue, allowed set and counters from one observation.
pub const Placement = struct {
    cpu: u32,
    allowed: u64,
    state: thread_mod.ThreadState,
    migrations: u64,
    settings: fair.Settings,
    counters: @import("runtime.zig").Counters,
};

/// The caller keeps the thread alive until this snapshot completes.
pub fn placement(t: *Thread) Placement {
    const owner = lockOwner(t);
    defer owner.unlock();
    return .{
        .cpu = owner.id,
        .allowed = t.allowed.load(.acquire),
        .state = t.state,
        .migrations = t.migrations,
        .settings = t.fair.settings,
        .counters = t.runtime.snapshot(time.uptimeUs()),
    };
}

/// Get policy and weight while retaining a stable queue owner.
pub fn settings(t: *Thread) fair.Settings {
    const owner = lockOwner(t);
    defer owner.unlock();
    return t.fair.settings;
}

/// The process layer serializes permission checks with updates. Charge a
/// running interval at the old weight before changing future service.
pub fn setSettings(t: *Thread, value: fair.Settings) void {
    const owner = lockOwner(t);
    if (t.state == .running) {
        const now = time.uptimeUs();
        owner.rq.ready.account(&t.fair, now);
        owner.rq.meter.priority(value.nice > 0, now);
        t.slice_remaining = @min(t.slice_remaining, value.ticks());
    }
    t.fair.settings = value;
    const reschedule_now = (t.state == .running or t.state == .ready) and owner.rq.ready.ready();
    if (reschedule_now) percpu.byId(owner.id).need_resched.store(true, .release);
    owner.unlock();
    if (reschedule_now and owner.id != percpu.currentCpuId()) hal.Smp.sendIpi(percpu.byId(owner.id).arch_id);
}

/// Discovered CPUs that failed startup cannot receive runnable work.
pub fn onlineMask() u64 {
    var set: u64 = 0;
    var i: u32 = 0;
    while (i < percpu.totalCount()) : (i += 1) {
        if (percpu.byId(i).online.load(.acquire)) set |= masks.bit(i);
    }
    return set;
}

/// Sample each online CPU under its own queue lock. Individual rows are
/// coherent and the aggregate covers every CPU even for a partial request.
/// No remote queues are nested and no caller memory is accessed here.
pub fn counters(out: *monitor.System, rows: []monitor.Cpu) usize {
    var n: usize = 0;
    var loads: [3]u64 = @splat(0);
    out.cpu = .{};
    out.online = 0;
    var mask = onlineMask();
    while (mask != 0) : (mask &= mask - 1) {
        const id = @ctz(mask);
        const rq = &run_queues[id];
        const guard = rq.lock.lock();
        var row = rq.meter.sample(time.uptimeUs());
        const cpu = percpu.byId(id);
        row.ticks = cpu.ticks.load(.monotonic);
        row.ipis = cpu.ipi_count.load(.monotonic);
        row.external = cpu.external_count.load(.monotonic);
        row.id = id;
        row.runnable = rq.meter.runnable(rq.ready.queued);
        const current = rq.meter.load.values;
        rq.lock.unlock(guard);
        for (&loads, current) |*all, local| all.* +|= local;
        out.cpu.add(row);
        out.online += 1;
        if (n < rows.len) {
            rows[n] = row;
            n += 1;
        }
    }
    for (&out.loads, loads) |*dst, value| dst.* = (value +| (1 << 15)) >> 16;
    out.uptime_us = time.uptimeUs();
    out.tasks = live_threads.load(.monotonic);
    out.created = created_threads.load(.monotonic);
    return n;
}

/// A task can be asleep on a timer or external wait list. Keep that wait
/// intact and have the target honor the mask on its next return to user.
pub fn setAffinity(t: *Thread, requested: u64) error{InvalidArgument}!void {
    const allowed = try masks.restrict(requested, onlineMask());
    const owner = lockOwner(t);
    t.allowed.store(allowed, .release);
    const kick = masks.bit(owner.id) & allowed == 0 and t.state == .running and owner.id != percpu.currentCpuId();
    owner.unlock();
    if (kick) hal.Smp.sendIpi(percpu.byId(owner.id).arch_id);
}

fn changeMode(user: bool) void {
    const t = currentThread();
    const rq = &run_queues[percpu.currentCpuId()];
    const guard = rq.lock.lock();
    defer rq.lock.unlock(guard);
    const now = time.uptimeUs();
    t.runtime.enter(user, now);
    rq.meter.enter(if (!user) .system else if (t.fair.settings.nice > 0) .nice else .user, now);
}

/// Charge user time before handling any trap from userspace, including
/// timer interrupts. Nested kernel interrupts leave the mode unchanged.
pub fn enterKernel() void {
    changeMode(false);
}

/// Begin a user interval only after all deferred kernel work has finished.
pub fn resumeUser() void {
    const t = currentThread();
    // The trap path has restored the private thread stack and masked
    // interrupts. No rank, waiter or per-CPU reference may cross this point.
    while (true) {
        const allowed = t.allowed.load(.acquire);
        const cpu = percpu.current();
        if (allowed & masks.bit(cpu.cpu_id) != 0) break;
        migrateCurrent(cpu, t, masks.select(allowed, rr_cpu_cursor.fetchAdd(1, .monotonic)));
        // The destination may have executed an earlier image at the same
        // addresses. A second affinity change may also have raced the move.
        hal.Cpu.syncInstructionCache();
    }
    changeMode(true);
}

noinline fn migrateCurrent(cpu: *percpu.PerCpu, t: *Thread, target: u32) void {
    std.debug.assert(!hal.Cpu.irqEnabled() and cpu.spinlock_depth == 0 and cpu.preempt_disable_depth == 0);
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);
    if (t.allowed.load(.acquire) & masks.bit(target) == 0) {
        unlockRunQueueIrqDisabled(rq, ticket);
        return;
    }
    std.debug.assert(t.state == .running and rq.transfer_cpu == null and t.user_context != null);
    t.state = .ready;
    rq.transfer_cpu = target;
    switchToNextLocked(cpu, rq, t, ticket, false);
}

/// Count a resolved user fault once, distinguishing actual storage reads.
pub fn recordFault(from_storage: bool) void {
    const t = currentThread();
    const rq = &run_queues[percpu.currentCpuId()];
    const guard = rq.lock.lock();
    defer rq.lock.unlock(guard);
    const totals = &t.runtime.totals;
    if (from_storage) totals.major_faults +|= 1 else totals.minor_faults +|= 1;
}

/// Spawns a new guard-paged kernel thread and schedules it on `target_cpu` (or round-robin across online CPUs).
pub fn spawn(
    name: []const u8,
    entry_fn: EntryFn,
    arg: usize,
    target_cpu: ?u32,
) !*Thread {
    const online = onlineMask();
    const cpu_id = if (target_cpu) |id| blk: {
        if (id >= percpu.max_cpus or masks.bit(id) & online == 0) return error.OfflineCpu;
        break :blk id;
    } else masks.select(online, rr_cpu_cursor.fetchAdd(1, .monotonic));

    const t = try Thread.createKernel(resources.get().allocator, name, entry_fn, arg, cpu_id);
    enqueueReady(t);
    return t;
}

/// Prepare a user thread. Publish its process links before calling enqueueReady.
pub fn createUserThread(
    name: []const u8,
    user_context: *anyopaque,
    pt_root: hal.Mmu.PageTableRoot,
    initial_frame: hal.Trap.TrapFrame,
) !*Thread {
    const creator = currentThread();
    const inherited = placement(creator);
    const allowed = if (creator.user_context != null) inherited.allowed else onlineMask();
    const cpu_id = masks.select(allowed, rr_cpu_cursor.fetchAdd(1, .monotonic));
    const t = try Thread.createUser(
        resources.get().allocator,
        name,
        user_context,
        pt_root,
        initial_frame,
        userThreadBootstrap,
        cpu_id,
    );
    t.allowed.store(allowed, .release);
    t.fair.settings = inherited.settings.child();
    return t;
}

fn userThreadBootstrap(_: usize) void {
    const cur = currentThread();
    // The image may have been written on another CPU.
    hal.Cpu.syncInstructionCache();
    hal.Trap.returnToUser(&cur.initial_user_frame, cur.kernel_stack_top);
}

/// Voluntarily yields the CPU to the next ready thread on the calling CPU.
pub fn yield() void {
    reschedule(true);
}

fn reschedule(voluntary: bool) void {
    const saved = hal.Cpu.saveAndDisableIrq();
    const cpu = percpu.current();
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);
    const prev = currentThread();
    if (!prev.is_idle) {
        std.debug.assert(prev.state == .running);
        prev.state = .ready;
    }
    switchToNextLocked(cpu, rq, prev, ticket, voluntary);
    hal.Cpu.restoreIrq(saved);
}

/// Suspends the calling thread for at least `ms` milliseconds.
pub fn sleepMs(ms: u64) void {
    const deadline = time.uptimeUs() + ms * 1000;
    const my_saved_irq = hal.Cpu.saveAndDisableIrq();
    const cpu = percpu.current();
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);

    const prev = currentThread();
    std.debug.assert(!prev.is_idle);
    prev.state = .sleeping;
    prev.wake_deadline_us = deadline;
    rq.sleep_list.append(&prev.rq_node);

    switchToNextLocked(cpu, rq, prev, ticket, false);
    hal.Cpu.restoreIrq(my_saved_irq);
}

/// Atomically blocks the calling thread onto `wait_list` while releasing `ext_lock` (lost-wakeup-free).
pub fn blockCurrentOnWaitList(
    ext_lock: *spinlock.IrqSpinLock,
    ext_guard: spinlock.IrqGuard,
    wait_list: *std.DoublyLinkedList,
) void {
    const cpu = percpu.current();
    const prev = currentThread();
    std.debug.assert(!prev.is_idle);

    // 1. Append to waiter queue while caller still owns `ext_lock`.
    wait_list.append(&prev.wait_node);

    // 2. Acquire local RunQueue lock (rank 6 > ext_lock rank) before releasing `ext_lock`.
    const rq = &run_queues[cpu.cpu_id];
    const rq_ticket = lockRunQueueIrqDisabled(rq);
    prev.state = .blocked;

    // 3. Release external lock without re-enabling interrupts; `rq.lock` protects stack switch.
    ext_lock.unlockKeepIrqDisabled(ext_guard);

    // 4. Switch to next runnable thread; returns when awakened and rescheduled.
    switchToNextLocked(cpu, rq, prev, rq_ticket, false);

    // 5. Restore the calling thread's original pre-lock IRQ state.
    hal.Cpu.restoreIrq(ext_guard.saved_irq);
}

/// Hand off the event lock to the local queue before publishing the sleep.
/// The timer and a device notification compete under this same queue lock.
/// Infinite waits have no timer entry. Returns true if the deadline won.
pub fn waitIoLocked(lock: *spinlock.IrqSpinLock, guard: spinlock.IrqGuard, deadline: u64) bool {
    const cpu = percpu.current();
    const prev = currentThread();
    std.debug.assert(!prev.is_idle and cpu.spinlock_depth == 1);
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);
    prev.io_expired = false;
    prev.state = .waiting_io;
    prev.wake_deadline_us = deadline;
    if (deadline != std.math.maxInt(u64)) rq.sleep_list.append(&prev.rq_node);
    lock.unlockKeepIrqDisabled(guard);
    switchToNextLocked(cpu, rq, prev, ticket, false);
    hal.Cpu.restoreIrq(guard.saved_irq);
    return prev.io_expired;
}

/// Wake a normal wait queue member without disturbing a timed I/O wait.
pub fn wakeThread(t: *Thread) void {
    wake(t, .blocked);
}

/// Signal an I/O waiter. Late arrivals cannot wake an unrelated later sleep.
pub fn wakeIo(t: *Thread) void {
    wake(t, .waiting_io);
}

fn wake(t: *Thread, expected: thread_mod.ThreadState) void {
    const owner = lockOwner(t);
    const cpu_id = owner.id;
    const rq = owner.rq;
    var should_ipi = false;

    if (t.state == expected) {
        if (expected == .waiting_io and t.wake_deadline_us != std.math.maxInt(u64))
            rq.sleep_list.remove(&t.rq_node);
        t.state = .ready;
        rq.ready.put(&t.fair);
        should_ipi = requestDispatch(cpu_id, t) and cpu_id != percpu.currentCpuId();
    }
    owner.unlock();

    if (should_ipi) {
        hal.Smp.sendIpi(percpu.byId(cpu_id).arch_id);
    }
}

/// Terminates the currently running kernel thread and switches away permanently.
pub fn exitCurrentThread() noreturn {
    _ = hal.Cpu.saveAndDisableIrq();
    const cpu = percpu.current();
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);

    const prev = currentThread();
    std.debug.assert(!prev.is_idle);
    prev.state = .exited;
    _ = live_threads.fetchSub(1, .monotonic);

    switchToNextLocked(cpu, rq, prev, ticket, false);
    unreachable;
}

/// Per-CPU timer tick hook: wakes expired sleepers and requests slice preemption.
pub fn onTimerTick() void {
    const cpu = percpu.current();
    // Every timer IRQ, even one interrupting a deep file write, must
    // have the full budget of this CPU's private stack available.
    const now_us = time.uptimeUs();
    const sp = @intFromPtr(&now_us);
    std.debug.assert(sp >= cpu.irq_stack_base.value and sp < irqStackTop());
    _ = cpu.ticks.fetchAdd(1, .release);

    const rq = &run_queues[cpu.cpu_id];
    const guard = rq.lock.lock();

    const cur = currentThread();
    if (!cur.is_idle) rq.ready.account(&cur.fair, now_us);
    rq.meter.load.tick(now_us, rq.meter.runnable(rq.ready.queued));

    // Wake any threads on this CPU whose sleep deadline has expired.
    var cursor = rq.sleep_list.first;
    while (cursor) |node| {
        const next_node = node.next;
        const t: *Thread = @fieldParentPtr("rq_node", node);
        if (now_us >= t.wake_deadline_us) {
            rq.sleep_list.remove(node);
            if (t.state == .waiting_io) t.io_expired = true;
            t.state = .ready;
            rq.ready.put(&t.fair);
            _ = requestDispatch(cpu.cpu_id, t);
        }
        cursor = next_node;
    }

    if (!cur.is_idle) {
        if (cur.slice_remaining > 1) {
            cur.slice_remaining -= 1;
        } else {
            cur.slice_remaining = 0;
            if (rq.ready.ready()) {
                cpu.need_resched.store(true, .release);
            }
        }
    } else if (rq.ready.ready()) {
        cpu.need_resched.store(true, .release);
    }

    rq.lock.unlock(guard);
}

/// Inter-Processor Interrupt handler invoked on Supervisor Software Interrupts.
pub fn onSoftwareIpi() void {
    if (panic_halt_peers.load(.acquire)) {
        hal.Cpu.disableIrq();
        while (true) {
            hal.Cpu.halt();
        }
    }
    const cpu = percpu.current();
    _ = cpu.ipi_count.fetchAdd(1, .acq_rel);
    cpu.need_resched.store(true, .release);
}

/// Trap-exit preemption hook called right before `sret`.
pub fn onIrqExit() void {
    const cpu = percpu.current();
    if (cpu.spinlock_depth != 0 or cpu.preempt_disable_depth != 0) return;
    if (cpu.need_resched.swap(false, .acq_rel)) {
        reschedule(false);
    }
}

/// Broadcasts an emergency stop IPI to all peer online CPUs during a fatal panic.
pub fn broadcastStopPeers() void {
    panic_halt_peers.store(true, .seq_cst);
    const self_id = percpu.currentCpuId();
    const total = percpu.totalCount();
    for (0..total) |i| {
        const cid: u32 = @intCast(i);
        if (cid == self_id) continue;
        if (percpu.byId(cid).online.load(.acquire)) {
            hal.Smp.sendIpi(percpu.byId(cid).arch_id);
        }
    }
}

/// Wakes all secondary CPUs discovered in `BootInfo` and waits for them to come online.
pub fn bringUpSecondaryCpus(info: *const boot_info.BootInfo) !u32 {
    const root = resources.get().root;

    for (info.cpu_descriptors) |desc| {
        if (desc.is_bsp) continue;
        if (desc.cpu_id >= percpu.max_cpus) continue;

        // Allocate a dedicated 16 KiB guard-paged boot/idle stack for each secondary CPU.
        const stack_base = try mapCpuStack();
        const stack_top: usize = @intCast(stack_base.add(thread_mod.cpu_stack_size).value);

        ap_boot_contexts[desc.cpu_id] = .{
            .cpu_id = desc.cpu_id,
            .arch_id = desc.arch_id,
            .stack_top = stack_top,
            .per_cpu_ptr = @intFromPtr(percpu.byId(desc.cpu_id)),
            .kernel_pt_root_phys = root.root_phys,
            .paging_levels = root.levels,
            .entry_fn = secondaryCpuMain,
        };

        if (!hal.Smp.startSecondaryCpu(desc, &ap_boot_contexts[desc.cpu_id])) {
            resources.get().unmap_stack(stack_base, thread_mod.stack_guard_size);
            log.warn(.smp, "Failed to signal secondary CPU {d} (arch_id={d})", .{ desc.cpu_id, desc.arch_id });
        }
    }

    // Wait up to 2 seconds for all discovered CPUs to check in online.
    const expected = percpu.totalCount();
    const deadline_us = time.uptimeUs() + 2_000_000;
    while (percpu.onlineCount() < expected and time.uptimeUs() < deadline_us) {
        hal.Cpu.pause();
    }
    return percpu.onlineCount();
}

/// Architecture-independent entry point executed on every secondary CPU after `ap_entry.S`.
fn secondaryCpuMain(cpu_id: u32) noreturn {
    const cpu = percpu.current();
    std.debug.assert(cpu.cpu_id == cpu_id);

    resources.get().init_secondary(cpu.arch_id);
    hal.Cpu.enableCoreInterruptSources();
    initCurrentCpu() catch @panic("AP scheduler init failed");
    percpu.markCurrentOnline();

    log.info(.smp, "Secondary CPU online (cpu_id={d}, arch_id={d})", .{ cpu.cpu_id, cpu.arch_id });

    time.armNextTick();
    hal.Cpu.enableIrq();

    // Enter per-CPU idle loop; timer ticks and IPIs preempt immediately when threads arrive.
    while (true) {
        if (percpu.current().need_resched.swap(false, .acq_rel)) {
            yield();
        }
        hal.Cpu.halt();
    }
}

/// C-ABI thread bootstrap invoked by `context.S:riscvThreadTrampoline` for newly spawned threads.
export fn kernelThreadBootstrap(entry_ptr: usize, arg: usize) callconv(.c) noreturn {
    finishSwitchLockOnly();
    hal.Cpu.enableIrq();

    const entry_fn: EntryFn = @ptrFromInt(entry_ptr);
    entry_fn(arg);
    exitCurrentThread();
}

// Called with the target queue locked. Batch and idle work can await
// the next slice on a busy CPU, but a halted CPU always needs an IPI.
fn requestDispatch(id: u32, waking: *Thread) bool {
    const cpu = percpu.byId(id);
    const current: *Thread = @ptrCast(@alignCast(cpu.current_thread.?));
    if (!waking.fair.settings.requestsDispatch(if (current.is_idle) null else current.fair.settings.class)) return false;
    cpu.need_resched.store(true, .release);
    return true;
}

/// Publish a new non-idle thread once its owner has committed its identity.
pub fn enqueueReady(t: *Thread) void {
    _ = created_threads.fetchAdd(1, .monotonic);
    _ = live_threads.fetchAdd(1, .monotonic);
    admit(t);
}

// A transfer also arrives here after its source stack goes inactive.
fn admit(t: *Thread) void {
    const cpu_id = t.home_cpu.load(.acquire);
    const rq = &run_queues[cpu_id];
    const guard = rq.lock.lock();
    t.state = .ready;
    rq.ready.admit(&t.fair);
    const notify = requestDispatch(cpu_id, t);
    rq.lock.unlock(guard);

    if (notify and cpu_id != percpu.currentCpuId()) {
        hal.Smp.sendIpi(percpu.byId(cpu_id).arch_id);
    }
}

fn lockRunQueueIrqDisabled(rq: *RunQueue) u32 {
    percpu.current().spinlock_depth += 1;
    const my_ticket = rq.lock.next_ticket.fetchAdd(1, .monotonic);
    while (rq.lock.now_serving.load(.acquire) != my_ticket) {
        hal.Cpu.pause();
    }
    return my_ticket;
}

fn unlockRunQueueIrqDisabled(rq: *RunQueue, ticket: u32) void {
    rq.lock.now_serving.store(ticket +% 1, .release);
    const cpu = percpu.current();
    std.debug.assert(cpu.spinlock_depth > 0);
    cpu.spinlock_depth -= 1;
}

fn finishSwitchLockOnly() void {
    const cpu = percpu.current();
    const rq = &run_queues[cpu.cpu_id];
    if (rq.switched_out_thread) |out_t| {
        rq.switched_out_thread = null;
        if (rq.transfer_cpu) |dest| {
            // The outgoing task is still live and cannot exit until the
            // destination runs it. Publish runtime and ownership together
            // before releasing the source. Never nest two run queue locks.
            rq.transfer_cpu = null;
            out_t.migrations +|= 1;
            out_t.on_cpu.store(false, .release);
            out_t.home_cpu.store(dest, .release);
            unlockRunQueueIrqDisabled(rq, rq.active_ticket);
            admit(out_t);
            return;
        }
        // An exiting task may be reaped immediately after this store.
        out_t.on_cpu.store(false, .release);
    }
    unlockRunQueueIrqDisabled(rq, rq.active_ticket);
}

fn switchToNextLocked(cpu: *percpu.PerCpu, rq: *RunQueue, prev: *Thread, ticket: u32, voluntary: bool) void {
    const now = time.uptimeUs();
    const requeue = !prev.is_idle and prev.state == .ready and rq.transfer_cpu == null;
    if (!prev.is_idle) rq.ready.account(&prev.fair, now);
    if (rq.transfer_cpu != null) rq.ready.detach(&prev.fair);

    const chosen = rq.ready.select(if (requeue) &prev.fair else null, voluntary);
    const next: *Thread = if (chosen) |entity|
        @fieldParentPtr("fair", entity)
    else
        @ptrCast(@alignCast(cpu.idle_thread.?));
    next.state = .running;
    next.slice_remaining = next.fair.settings.ticks();
    next.fair.since = now;

    if (next == prev) {
        unlockRunQueueIrqDisabled(rq, ticket);
        return;
    }
    rq.meter.dispatch(next.is_idle, now);
    if (prev.user_context != null) prev.runtime.pause(prev.state == .ready, now);
    if (next.user_context != null) next.runtime.enter(false, now);
    next.on_cpu.store(true, .release);
    cpu.current_thread = @ptrCast(next);
    rq.active_ticket = ticket;
    rq.switched_out_thread = prev;

    // Switch hardware address space before jumping onto `next`'s stack so any exiting
    // process's page table is guaranteed inactive once `prev.on_cpu` drops to false.
    const target_root = next.user_pt_root orelse resources.get().root;
    if (!target_root.isActive()) {
        target_root.activate();
    }

    hal.Context.switchContext(&prev.saved_sp, next.saved_sp);

    // Resumed later on `prev`: release the incoming switch's runqueue ticket lock.
    finishSwitchLockOnly();
}
