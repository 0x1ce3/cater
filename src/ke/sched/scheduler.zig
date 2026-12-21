//! Per-CPU preemptive round-robin kernel thread scheduler and SMP coordinator.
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
const log = @import("../log.zig");
const spinlock = @import("../sync/spinlock.zig");
const thread_mod = @import("thread.zig");
const mm_slab = @import("../../mm/slab.zig");
const mm_vmo = @import("../../mm/vmo.zig");
const mm_kernel = @import("../../mm/kernel_space.zig");
const boot_info = @import("../../boot/boot_info.zig");
const plic = @import("../../drivers/irq/plic.zig");

pub const Thread = thread_mod.Thread;
pub const EntryFn = thread_mod.EntryFn;

const RunQueue = struct {
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.scheduler_rq),
    ready_list: std.DoublyLinkedList = .{},
    sleep_list: std.DoublyLinkedList = .{},
    /// Ticket held across `switchContext` and released by the incoming thread.
    active_ticket: u32 = 0,
    /// Outgoing thread whose `on_cpu` flag is cleared after `switchContext` leaves its stack.
    switched_out_thread: ?*Thread = null,
};

var run_queues: [percpu.max_cpus]RunQueue align(64) = @splat(.{});
var rr_cpu_cursor: std.atomic.Value(u32) = .init(0);
var panic_halt_peers: std.atomic.Value(bool) = .init(false);
var ap_boot_contexts: [percpu.max_cpus]hal.cpu_types.SecondaryBootContext = undefined;

// The VMAR retains these mappings for the lifetime of each online CPU.
fn mapCpuStack() !@import("../../mm/addr.zig").VirtAddr {
    const vmo = try mm_vmo.VmObject.createAnonymous(mm_slab.allocator(), thread_mod.default_stack_size);
    defer vmo.release();
    return mm_kernel.kernelVmar().mapVmo(vmo, hal.mmu_types.PageFlags.kernel_rw, thread_mod.stack_guard_size);
}

/// Return the aligned upper bound while local interrupts are masked.
pub fn irqStackTop() usize {
    const base = percpu.current().irq_stack_base;
    std.debug.assert(!base.isNull());
    return @intCast(base.add(thread_mod.default_stack_size).value);
}

/// Initialize the guarded interrupt stack and idle thread before IRQs.
pub fn initCurrentCpu() !void {
    const cpu = percpu.current();
    cpu.irq_stack_base = try mapCpuStack();
    const idle = try Thread.createIdle(mm_slab.allocator(), cpu.cpu_id);
    cpu.idle_thread = @ptrCast(idle);
    cpu.current_thread = @ptrCast(idle);
}

/// Returns the currently executing `*Thread` on the calling CPU.
pub inline fn currentThread() *Thread {
    const ptr = percpu.current().current_thread orelse @panic("scheduler not initialized on CPU");
    return @ptrCast(@alignCast(ptr));
}

/// Observe a pinned user thread, including a running interval on another
/// hart. The caller retains the thread until its home queue is released.
pub fn usage(t: *Thread) @import("runtime.zig").Counters {
    const rq = &run_queues[t.home_cpu];
    const guard = rq.lock.lock();
    defer rq.lock.unlock(guard);
    return t.runtime.snapshot(time.uptimeUs());
}

fn changeMode(user: bool) void {
    const t = currentThread();
    const rq = &run_queues[t.home_cpu];
    const guard = rq.lock.lock();
    defer rq.lock.unlock(guard);
    t.runtime.enter(user, time.uptimeUs());
}

/// Charge user time before handling any trap from userspace, including
/// timer interrupts. Nested kernel interrupts leave the mode unchanged.
pub fn enterKernel() void {
    changeMode(false);
}

/// Begin a user interval only after all deferred kernel work has finished.
pub fn resumeUser() void {
    changeMode(true);
}

/// Count a resolved user fault once, distinguishing actual storage reads.
pub fn recordFault(from_storage: bool) void {
    const t = currentThread();
    const rq = &run_queues[t.home_cpu];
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
    const total = percpu.totalCount();
    const cpu_id: u32 = if (target_cpu) |c|
        @min(c, total - 1)
    else
        rr_cpu_cursor.fetchAdd(1, .monotonic) % total;

    const t = try Thread.createKernel(mm_slab.allocator(), name, entry_fn, arg, cpu_id);
    enqueueReady(t);
    return t;
}

/// Prepare a user thread. Publish its process links before calling enqueueReady.
pub fn createUserThread(
    name: []const u8,
    user_context: *anyopaque,
    pt_root: hal.Mmu.PageTableRoot,
    initial_frame: hal.Trap.TrapFrame,
    target_cpu: ?u32,
) !*Thread {
    const total = percpu.totalCount();
    const cpu_id: u32 = if (target_cpu) |c|
        @min(c, total - 1)
    else
        rr_cpu_cursor.fetchAdd(1, .monotonic) % total;

    return Thread.createUser(
        mm_slab.allocator(),
        name,
        user_context,
        pt_root,
        initial_frame,
        userThreadBootstrap,
        cpu_id,
    );
}

fn userThreadBootstrap(_: usize) void {
    const cur = currentThread();
    // The image may have been written on another CPU.
    hal.Cpu.syncInstructionCache();
    hal.Trap.returnToUser(&cur.initial_user_frame, cur.kernel_stack_top);
}

/// Voluntarily yields the CPU to the next ready thread on the calling CPU.
pub fn yield() void {
    const my_saved_irq = hal.Cpu.saveAndDisableIrq();
    const cpu = percpu.current();
    const rq = &run_queues[cpu.cpu_id];
    const ticket = lockRunQueueIrqDisabled(rq);

    const prev = currentThread();
    if (!prev.is_idle and prev.state == .running) {
        prev.state = .ready;
        prev.slice_remaining = thread_mod.default_time_slice;
        rq.ready_list.append(&prev.rq_node);
    }

    switchToNextLocked(cpu, rq, prev, ticket);
    hal.Cpu.restoreIrq(my_saved_irq);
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

    switchToNextLocked(cpu, rq, prev, ticket);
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
    switchToNextLocked(cpu, rq, prev, rq_ticket);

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
    switchToNextLocked(cpu, rq, prev, ticket);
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
    const cpu_id = t.home_cpu;
    const rq = &run_queues[cpu_id];
    const guard = rq.lock.lock();
    var should_ipi = false;

    if (t.state == expected) {
        if (expected == .waiting_io and t.wake_deadline_us != std.math.maxInt(u64))
            rq.sleep_list.remove(&t.rq_node);
        t.state = .ready;
        t.slice_remaining = thread_mod.default_time_slice;
        rq.ready_list.append(&t.rq_node);
        percpu.byId(cpu_id).need_resched.store(true, .release);
        should_ipi = (cpu_id != percpu.currentCpuId());
    }
    rq.lock.unlock(guard);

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

    switchToNextLocked(cpu, rq, prev, ticket);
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

    // Wake any threads on this CPU whose sleep deadline has expired.
    var cursor = rq.sleep_list.first;
    while (cursor) |node| {
        const next_node = node.next;
        const t: *Thread = @fieldParentPtr("rq_node", node);
        if (now_us >= t.wake_deadline_us) {
            rq.sleep_list.remove(node);
            if (t.state == .waiting_io) t.io_expired = true;
            t.state = .ready;
            t.slice_remaining = thread_mod.default_time_slice;
            rq.ready_list.append(&t.rq_node);
            cpu.need_resched.store(true, .release);
        }
        cursor = next_node;
    }

    const cur = currentThread();
    if (!cur.is_idle) {
        if (cur.slice_remaining > 1) {
            cur.slice_remaining -= 1;
        } else {
            cur.slice_remaining = 0;
            if (rq.ready_list.first != null) {
                cpu.need_resched.store(true, .release);
            }
        }
    } else if (rq.ready_list.first != null) {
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
        yield();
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
    const root = mm_kernel.rootPageTable();

    for (info.cpu_descriptors) |desc| {
        if (desc.is_bsp) continue;
        if (desc.cpu_id >= percpu.max_cpus) continue;

        // Allocate a dedicated 16 KiB guard-paged boot/idle stack for each secondary CPU.
        const stack_base = try mapCpuStack();
        const stack_top: usize = @intCast(stack_base.add(thread_mod.default_stack_size).value);

        ap_boot_contexts[desc.cpu_id] = .{
            .cpu_id = desc.cpu_id,
            .arch_id = desc.arch_id,
            .stack_top = stack_top,
            .per_cpu_ptr = @intFromPtr(percpu.byId(desc.cpu_id)),
            .kernel_pt_root_phys = root.root_phys.value,
            .paging_levels = root.levels,
            .entry_fn = secondaryCpuMain,
        };

        if (!hal.Smp.startSecondaryCpu(desc, &ap_boot_contexts[desc.cpu_id])) {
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

    if (plic.primary.initialized) {
        plic.primary.initHartContext(@intCast(cpu.arch_id));
    }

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

/// Publish a fully initialized new thread exactly once.
pub fn enqueueReady(t: *Thread) void {
    const cpu_id = t.home_cpu;
    const rq = &run_queues[cpu_id];
    const guard = rq.lock.lock();
    t.state = .ready;
    rq.ready_list.append(&t.rq_node);
    percpu.byId(cpu_id).need_resched.store(true, .release);
    rq.lock.unlock(guard);

    if (cpu_id != percpu.currentCpuId() and percpu.byId(cpu_id).online.load(.acquire)) {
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
        out_t.on_cpu.store(false, .release);
    }
    unlockRunQueueIrqDisabled(rq, rq.active_ticket);
}

fn switchToNextLocked(cpu: *percpu.PerCpu, rq: *RunQueue, prev: *Thread, ticket: u32) void {
    const next: *Thread = if (rq.ready_list.popFirst()) |node|
        @fieldParentPtr("rq_node", node)
    else
        @ptrCast(@alignCast(cpu.idle_thread.?));

    if (next == prev) {
        if (prev.state == .ready) prev.state = .running;
        unlockRunQueueIrqDisabled(rq, ticket);
        return;
    }

    if (prev.user_context != null or next.user_context != null) {
        const now = time.uptimeUs();
        if (prev.user_context != null) prev.runtime.pause(prev.state == .ready, now);
        if (next.user_context != null) next.runtime.enter(false, now);
    }
    next.state = .running;
    next.slice_remaining = thread_mod.default_time_slice;
    next.on_cpu.store(true, .release);
    cpu.current_thread = @ptrCast(next);
    rq.active_ticket = ticket;
    rq.switched_out_thread = prev;

    // Switch hardware address space before jumping onto `next`'s stack so any exiting
    // process's page table is guaranteed inactive once `prev.on_cpu` drops to false.
    const target_root = next.user_pt_root orelse mm_kernel.rootPageTable();
    if (hal.Mmu.currentSatp() != target_root.satpValue()) {
        target_root.activate();
    }

    hal.Context.switchContext(&prev.saved_sp, next.saved_sp);

    // Resumed later on `prev`: release the incoming switch's runqueue ticket lock.
    finishSwitchLockOnly();
}
