//! Kernel integration tests for SMP. The test thread owns the fixtures.
//! Workers publish completion before the next suite can reuse resources.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const log = @import("../core/diagnostics/log.zig");
const percpu = @import("../core/percpu.zig");
const time = @import("../core/time.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const mutex_mod = @import("../core/sched/mutex.zig");
const mm_frame = @import("../memory/frame.zig");
const mm_slab = @import("../memory/slab.zig");
const mm_kernel = @import("../memory/kernel_space.zig");

/// Verify secondary harts, interrupt stacks and IPI delivery.
pub fn testSmpAndIpi() void {
    const total = percpu.totalCount();
    if (percpu.onlineCount() != total) @panic("ktest[1]: not all CPUs came online");

    const root = mm_kernel.rootPageTable();
    const tick_deadline = time.uptimeUs() + 500_000;
    for (0..total) |i| {
        const cpu = percpu.byId(@intCast(i));
        const base = cpu.irq_stack_base;
        if (base.isNull() or root.translate(base) == null or
            root.translate(.fromInt(base.value - mm_frame.page_size)) != null)
            @panic("ktest[1]: unguarded IRQ stack");
        for (0..i) |prior| {
            if (percpu.byId(@intCast(prior)).irq_stack_base.value == base.value)
                @panic("ktest[1]: shared IRQ stack");
        }
        const before = cpu.ticks.load(.acquire);
        while (cpu.ticks.load(.acquire) == before) {
            if (time.uptimeUs() > tick_deadline) @panic("ktest[1]: IRQ stack timer timeout");
            hal.Cpu.pause();
        }
    }
    for (1..total) |i| {
        const cid: u32 = @intCast(i);
        const before = percpu.byId(cid).ipi_count.load(.acquire);
        hal.Smp.sendIpi(percpu.byId(cid).arch_id);
        const deadline = time.uptimeUs() + 500_000;
        while (percpu.byId(cid).ipi_count.load(.acquire) == before) {
            if (time.uptimeUs() > deadline) @panic("ktest[1]: IPI delivery timeout");
            hal.Cpu.pause();
        }
    }
    log.info(.ktest, "[PASS 1/8] SMP topology ({d}/{d} CPUs online), guarded IRQ stacks & cross-CPU IPI", .{
        percpu.onlineCount(),
        total,
    });
}

var smp_mutex: mutex_mod.Mutex = .{};
var smp_shared_counter: u64 = 0;
var smp_workers_done: std.atomic.Value(u32) = .init(0);
var smp_cpus_seen_mask: std.atomic.Value(u64) = .init(0);

// IRQ handlers run elsewhere, but the trap and reschedule frames still
// share this worker's stack with any live syscall frames.
noinline fn exerciseStack(worker: usize) void {
    const thread = scheduler.currentThread();
    const base = thread.stack_base;
    const root = mm_kernel.rootPageTable();
    const page = mm_frame.page_size;
    if (base.isNull() or root.translate(.fromInt(base.value - page)) != null)
        @panic("ktest[3]: missing thread stack guard");
    const size = @import("../core/sched/thread.zig").default_stack_size;
    if (thread.kernel_stack_top + 16 != base.value + size)
        @panic("ktest[3]: misplaced trap save slot");
    for (0..size / page) |i| {
        if (root.translate(base.add(i * page)) == null) @panic("ktest[3]: thread stack hole");
    }

    var live: [16 * 1024]u8 = undefined;
    const memory: *volatile [live.len]u8 = &live;
    for (0..live.len / page) |i| memory[i * page] = @truncate(worker + i);
    const cpu = percpu.current();
    const tick = cpu.ticks.load(.acquire);
    const deadline = time.uptimeUs() + 500_000;
    while (cpu.ticks.load(.acquire) == tick) {
        if (time.uptimeUs() > deadline) @panic("ktest[3]: no timer on deep thread stack");
        hal.Cpu.pause();
    }
    scheduler.yield();
    for (0..live.len / page) |i| {
        if (memory[i * page] != @as(u8, @truncate(worker + i))) @panic("ktest[3]: thread stack clobbered");
    }
}

fn smpWorkerEntry(worker_idx: usize) void {
    exerciseStack(worker_idx);
    const my_cpu = percpu.currentCpuId();
    _ = smp_cpus_seen_mask.fetchOr(@as(u64, 1) << @intCast(my_cpu), .acq_rel);

    const gpa = mm_slab.allocator();
    for (0..32) |iter| {
        const buf = gpa.alloc(u8, 64 + (iter % 5) * 64) catch @panic("ktest[3]: SMP slab OOM");
        @memset(buf, @truncate(worker_idx + iter));
        if (buf[0] != @as(u8, @truncate(worker_idx + iter))) @panic("ktest[3]: SMP slab corruption");
        gpa.free(buf);

        const pa = mm_frame.allocPages(0) orelse @panic("ktest[3]: SMP buddy OOM");
        mm_frame.freePages(pa, 0);
    }

    for (0..50) |_| {
        smp_mutex.lock();
        const cur = smp_shared_counter;
        scheduler.yield();
        smp_shared_counter = cur + 1;
        smp_mutex.unlock();
    }

    _ = smp_workers_done.fetchAdd(1, .acq_rel);
}

/// Check mutual exclusion and worker preemption on all harts.
pub fn testPreemptiveThreadsAndMutex() void {
    // Force a notification between observation and park, including a
    // duplicate and an unrelated key. Cancellation must unlink the stack node.
    const io_wait = @import("../core/sched/io_wait.zig");
    const stats = &scheduler.currentThread().io_stats;
    const before = stats.avoided_sleeps;
    var keys: [1]usize = undefined;
    var waiter = io_wait.Waiter{ .keys = &keys };
    waiter.watch(&keys);
    io_wait.notify(&waiter);
    if (waiter.notified) @panic("unrelated I/O notification");
    io_wait.notify(&keys);
    io_wait.notify(&keys);
    waiter.wait(std.math.maxInt(u64));
    waiter.cancel();
    io_wait.notify(&keys);
    if (stats.avoided_sleeps != before + 1) @panic("lost pre-park notification");

    const total = percpu.totalCount();
    if (scheduler.spawn("offline", smpWorkerEntry, 0, total)) |_|
        @panic("ktest[3]: accepted nonexistent CPU")
    else |err| if (err != error.OfflineCpu) @panic("ktest[3]: unexpected scheduler error");
    const worker_count: u32 = 8;
    for (0..worker_count) |i| {
        const target: u32 = @intCast(i % total);
        _ = scheduler.spawn("smp-worker", smpWorkerEntry, i, target) catch @panic("ktest[3]: spawn failed");
    }

    while (smp_workers_done.load(.acquire) < worker_count) {
        scheduler.sleepMs(10);
    }

    const expected_counter: u64 = @as(u64, worker_count) * 50;
    if (smp_shared_counter != expected_counter) @panic("ktest[3]: Mutex counter race");

    const mask = smp_cpus_seen_mask.load(.acquire);
    const expected_mask = (@as(u64, 1) << @intCast(total)) - 1;
    if (mask != expected_mask) @panic("ktest[3]: workers did not execute across all CPUs");

    log.info(.ktest, "[PASS 3/8] 8 preemptive workers across all {d} CPUs (Mutex counter={d}, cpu_mask=0x{x})", .{
        total,
        smp_shared_counter,
        mask,
    });
}
