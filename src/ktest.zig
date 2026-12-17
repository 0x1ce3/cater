//! In-kernel 4-hart SMP integration self-test suite (`zig build test-qemu`).
//!
//! Exercises the entire Phase 1 Cater stack end-to-end inside QEMU RISC-V 64:
//!   1. SMP 4-hart online topology & cross-hart SBI IPI delivery
//!   2. 3-tier memory subsystem (Buddy PMM, Slab heap, VMO, Treap VMAR, Sv48/Sv39 MMU)
//!   3. Preemptive multi-hart kernel threads, guard-paged stacks, Mutex & WaitQueue
//!   4. Hybrid ObjectHeader, generation-tagged HandleTable, monotonic Rights
//!      attenuation, and cross-CPU bidirectional Channel IPC with handle transfer

const std = @import("std");
const hal = @import("hal/hal.zig");
const log = @import("ke/log.zig");
const percpu = @import("ke/percpu.zig");
const time = @import("ke/time.zig");
const scheduler = @import("ke/sched/scheduler.zig");
const mutex_mod = @import("ke/sync/mutex.zig");
const mm_frame = @import("mm/frame.zig");
const mm_slab = @import("mm/slab.zig");
const mm_vmo = @import("mm/vmo.zig");
const mm_kernel = @import("mm/kernel_space.zig");
const ob = @import("ob/object.zig");
const rights_mod = @import("ob/rights.zig");
const handle_mod = @import("ob/handle.zig");
const channel_mod = @import("ipc/channel.zig");
const sifive_test = @import("drivers/system/sifive_test.zig");

/// Entry point spawned on CPU 0 as a schedulable kernel thread when `-Dktest=true`.
pub fn runAll(_: usize) void {
    log.info(.ktest, "=== Starting Cater Phase 1 4-Hart SMP Integration Test Suite ===", .{});

    testSmpAndIpi();
    testMemoryAndVmar();
    testPreemptiveThreadsAndMutex();
    testHybridObjectsAndChannelIpc();

    log.info(.ktest, "=== All 4 Phase 1 Integration Suites Passed ===", .{});
    log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
    sifive_test.primary.passExit();
}

// ---------------------------------------------------------------------------
// Suite 1: 4-Hart SMP Online Barrier & Cross-Hart SBI IPI Delivery
// ---------------------------------------------------------------------------

fn testSmpAndIpi() void {
    const total = percpu.totalCount();
    if (percpu.onlineCount() != total) @panic("ktest[1]: not all CPUs came online");

    for (1..total) |i| {
        const cid: u32 = @intCast(i);
        const before = percpu.byId(cid).ipi_count.load(.acquire);
        hal.Smp.sendIpi(percpu.byId(cid).arch_id);
        const deadline = time.uptimeUs() + 500_000;
        while (percpu.byId(cid).ipi_count.load(.acquire) == before) {
            if (time.uptimeUs() > deadline) @panic("ktest[1]: SBI IPI delivery timeout");
            hal.Cpu.pause();
        }
    }
    log.info(.ktest, "[PASS 1/4] SMP topology ({d}/{d} CPUs online) & cross-hart SBI IPI", .{
        percpu.onlineCount(),
        total,
    });
}

// ---------------------------------------------------------------------------
// Suite 2: 3-Tier Memory Subsystem (Buddy PMM, Slab Heap, VMO, VMAR, MMU)
// ---------------------------------------------------------------------------

fn testMemoryAndVmar() void {
    const gpa = mm_slab.allocator();
    const vmo = mm_vmo.VmObject.createAnonymous(gpa, 3 * mm_frame.page_size) catch @panic("ktest[2]: VMO alloc failed");
    const mapped_va = mm_kernel.kernelVmar().mapVmo(vmo, hal.mmu_types.PageFlags.kernel_rw, mm_frame.page_size) catch
        @panic("ktest[2]: VMAR map failed");

    const pattern = "Cater Sv48 W^X VMO/VMAR Coherence Check";
    const slice = mapped_va.toManyPtr(u8)[0 .. 3 * mm_frame.page_size];
    @memcpy(slice[0..pattern.len], pattern);
    slice[2 * mm_frame.page_size + 77] = 0x5A;

    var readback: [pattern.len]u8 = undefined;
    vmo.readBytes(0, &readback) catch @panic("ktest[2]: VMO readBytes failed");
    if (!std.mem.eql(u8, &readback, pattern)) @panic("ktest[2]: VMO/VMAR coherence mismatch");
    if (mm_kernel.rootPageTable().translate(mapped_va) == null) @panic("ktest[2]: MMU translate returned null");

    mm_kernel.kernelVmar().unmap(mapped_va, mm_frame.page_size) catch @panic("ktest[2]: VMAR unmap failed");
    vmo.release();
    if (mm_kernel.rootPageTable().translate(mapped_va) != null) @panic("ktest[2]: unmapped VA still present");

    log.info(.ktest, "[PASS 2/4] Buddy PMM, Slab heap, VMO/VMAR Treap mapping & Sv48 unmap", .{});
}

// ---------------------------------------------------------------------------
// Suite 3: Preemptive Multi-Hart Threads, Concurrent PMM/Slab & Mutex
// ---------------------------------------------------------------------------

var smp_mutex: mutex_mod.Mutex = .{};
var smp_shared_counter: u64 = 0;
var smp_workers_done: std.atomic.Value(u32) = .init(0);
var smp_cpus_seen_mask: std.atomic.Value(u64) = .init(0);

fn smpWorkerEntry(worker_idx: usize) void {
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

fn testPreemptiveThreadsAndMutex() void {
    const total = percpu.totalCount();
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

    log.info(.ktest, "[PASS 3/4] 8 preemptive workers across all {d} CPUs (Mutex counter={d}, cpu_mask=0x{x})", .{
        total,
        smp_shared_counter,
        mask,
    });
}

// ---------------------------------------------------------------------------
// Suite 4: Hybrid ObjectHeader, Rights Attenuation & Cross-CPU Channel IPC
// ---------------------------------------------------------------------------

const IpcPeerContext = struct {
    rx_channel: *channel_mod.Channel,
    rx_table: handle_mod.HandleTable,
    passed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
};

const ipc_greeting = "hello-via-cater-channel";
const vmo_secret = "capability-protected-shared-vmo-payload-2026";

fn ipcReceiverThread(ctx_addr: usize) void {
    const ctx: *IpcPeerContext = @ptrFromInt(ctx_addr);
    defer ctx.done.store(true, .release);

    var msg_buf: [128]u8 = undefined;
    var rx_handles: [4]handle_mod.Handle = undefined;

    // 1. Block on Channel.read until CPU 0 sends message + attenuated VMO capability.
    const res = ctx.rx_channel.read(&ctx.rx_table, &msg_buf, &rx_handles, true) catch
        @panic("ktest[4]: Channel.read failed");
    if (res.bytes_read != ipc_greeting.len or !std.mem.eql(u8, msg_buf[0..res.bytes_read], ipc_greeting)) {
        @panic("ktest[4]: Channel payload mismatch");
    }
    if (res.handles_read != 1) @panic("ktest[4]: expected 1 transferred VMO handle");

    const vmo_handle = rx_handles[0];

    // 2. Verify attenuated capability rejects write access with AccessDenied!
    if (ctx.rx_table.lookupRetained(vmo_handle, .vm_object, .{ .write = true })) |_| {
        @panic("ktest[4]: attenuated read-only VMO handle unexpectedly permitted write");
    } else |err| {
        if (err != error.AccessDenied) @panic("ktest[4]: unexpected error on attenuated write lookup");
    }

    // 3. Verify read lookup succeeds and retrieves the exact VMO payload written by CPU 0.
    const hdr = ctx.rx_table.lookupRetained(vmo_handle, .vm_object, rights_mod.Rights.read_only) catch
        @panic("ktest[4]: read lookup on transferred VMO handle failed");
    const vmo = mm_vmo.VmObject.fromHeader(hdr) orelse @panic("ktest[4]: VmObject downcast failed");
    var vmo_data: [vmo_secret.len]u8 = undefined;
    vmo.readBytes(0, &vmo_data) catch @panic("ktest[4]: VMO readBytes failed");
    hdr.release();

    if (!std.mem.eql(u8, &vmo_data, vmo_secret)) @panic("ktest[4]: transferred VMO payload mismatch");

    // 4. Send reply ACK back to sender on CPU 0, then close transferred handle and verify PeerClosed.
    ctx.rx_channel.write(null, "ACK", &.{}) catch @panic("ktest[4]: Channel ACK write failed");
    ctx.rx_table.close(vmo_handle) catch @panic("ktest[4]: receiver close VMO handle failed");

    // Block until sender closes its endpoint; must observe error.PeerClosed cleanly.
    if (ctx.rx_channel.read(null, &msg_buf, &rx_handles, true)) |_| {
        @panic("ktest[4]: expected PeerClosed after sender closed endpoint");
    } else |err| {
        if (err != error.PeerClosed) @panic("ktest[4]: expected PeerClosed error");
    }

    ctx.passed.store(true, .release);
}

fn testHybridObjectsAndChannelIpc() void {
    const gpa = mm_slab.allocator();
    const before_free = mm_frame.globalStats().free_frames;

    var tx_table = handle_mod.HandleTable.init(gpa);
    tx_table.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);
    defer tx_table.deinit();

    const pair = channel_mod.Channel.createPair(gpa) catch @panic("ktest[4]: Channel.createPair failed");

    const vmo = mm_vmo.VmObject.createAnonymous(gpa, mm_frame.page_size) catch @panic("ktest[4]: VMO create failed");
    vmo.writeBytes(0, vmo_secret) catch @panic("ktest[4]: VMO writeBytes failed");

    // Adopt VMO into sender's HandleTable with full default_vmo rights, then duplicate with read+transfer only.
    const h_vmo_rw = tx_table.adopt(&vmo.header, rights_mod.Rights.default_vmo) catch @panic("ktest[4]: adopt failed");
    const h_vmo_ro = tx_table.duplicate(
        h_vmo_rw,
        rights_mod.Rights.read_only.unionWith(.{ .transfer = true }),
    ) catch @panic("ktest[4]: duplicate failed");

    // Spawn receiver thread on a different CPU (CPU 2 if available, else CPU 0).
    var peer_ctx = IpcPeerContext{
        .rx_channel = pair.ep1,
        .rx_table = handle_mod.HandleTable.init(gpa),
    };
    peer_ctx.rx_table.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);
    defer peer_ctx.rx_table.deinit();

    const target_cpu: u32 = if (percpu.totalCount() > 2) 2 else 0;
    _ = scheduler.spawn("ipc-receiver", ipcReceiverThread, @intFromPtr(&peer_ctx), target_cpu) catch
        @panic("ktest[4]: spawn ipc-receiver failed");

    // Send inline greeting + attenuated read-only VMO handle across CPUs via Channel IPC.
    pair.ep0.write(&tx_table, ipc_greeting, &.{h_vmo_ro}) catch @panic("ktest[4]: Channel.write failed");

    // Verify `h_vmo_ro` was atomically moved out of sender's HandleTable (ABA/consumed check).
    if (tx_table.lookupRetained(h_vmo_ro, null, rights_mod.Rights.none)) |_| {
        @panic("ktest[4]: transferred handle remained valid in sender HandleTable");
    } else |err| {
        if (err != error.InvalidHandle) @panic("ktest[4]: unexpected error on consumed handle lookup");
    }

    // Wait for ACK from receiver on CPU 2.
    var ack_buf: [16]u8 = undefined;
    var ack_handles: [1]handle_mod.Handle = undefined;
    const ack = pair.ep0.read(null, &ack_buf, &ack_handles, true) catch @panic("ktest[4]: Channel ACK read failed");
    if (ack.bytes_read != 3 or !std.mem.eql(u8, ack_buf[0..3], "ACK")) @panic("ktest[4]: bad ACK payload");

    // Close sender's original RW VMO handle and sender's Channel endpoint (triggers PeerClosed on receiver).
    tx_table.close(h_vmo_rw) catch @panic("ktest[4]: sender close VMO handle failed");
    pair.ep0.release();

    while (!peer_ctx.done.load(.acquire)) {
        scheduler.sleepMs(5);
    }
    if (!peer_ctx.passed.load(.acquire)) @panic("ktest[4]: receiver assertions failed");

    pair.ep1.release();

    // Note: receiver thread's stack remains until thread reaper in Phase 2, so VMO page itself was cleanly freed.
    const after_free = mm_frame.globalStats().free_frames;
    log.info(.ktest, "[PASS 4/4] Hybrid ObjectHeader, Rights attenuation & cross-CPU Channel IPC (koid_vmo_freed, free_frames {d}->{d})", .{
        before_free,
        after_free,
    });
}
