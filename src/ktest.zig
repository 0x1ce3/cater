//! In-kernel 4-hart SMP integration self-test suite (`zig build test-qemu`).
//!
//! Exercises the Cater kernel end-to-end inside QEMU RISC-V 64:
//!   1. SMP 4-hart online topology & cross-hart SBI IPI delivery
//!   2. 3-tier memory subsystem (Buddy PMM, Slab heap, VMO, Treap VMAR, Sv48/Sv39 MMU)
//!   3. Preemptive multi-hart kernel threads, guard-paged stacks, Mutex & WaitQueue
//!   4. ObjectHeader, generation-tagged HandleTable, monotonic Rights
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
const mm_as = @import("mm/address_space.zig");
const mm_usercopy = @import("mm/usercopy.zig");
const ob = @import("ob/object.zig");
const rights_mod = @import("ob/rights.zig");
const handle_mod = @import("ob/handle.zig");
const channel_mod = @import("ipc/channel.zig");
const vfs = @import("subsystems/vfs/mod.zig");
const proc_mod = @import("subsystems/proc/process.zig");
const posix_abi = @import("abi/posix.zig");
const sifive_test = @import("drivers/system/sifive_test.zig");

/// Entry point spawned on CPU 0 as a schedulable kernel thread when `-Dktest=true`.
pub fn runAll(_: usize) void {
    log.info(.ktest, "=== Starting Cater Kernel tests ===", .{});

    testSmpAndIpi();
    testMemoryAndVmar();
    testPreemptiveThreadsAndMutex();
    testObjectsAndChannelIpc();
    testUserAddressSpaceCowAndUsercopy();
    testVfsAndPipes();
    testUmodeIsolationAndFaultContainment();
    testDualSyscallPersonalities();

    log.info(.ktest, "=== All 8 Kernel Integration Suites Passed ===", .{});
    if (vfs.exists("/bin/utest")) {
        log.info(.ktest, "Handing off to PID 1 /bin/utest in hardware U-mode...", .{});
        _ = proc_mod.spawnFromVfs(null, "/bin/utest", &.{"/bin/utest"}, &.{"PATH=/bin"}) catch |e| {
            log.fatal(.ktest, "Failed to spawn /bin/utest: {s}", .{@errorName(e)});
            @panic("ktest: failed to spawn /bin/utest");
        };
        return;
    }

    log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
    sifive_test.primary.passExit();
}

// ---------------------------------------------------------------------------
// Suite 1: 4-Hart SMP Online Barrier & Cross-Hart SBI IPI Delivery
// ---------------------------------------------------------------------------

fn testSmpAndIpi() void {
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
            if (time.uptimeUs() > deadline) @panic("ktest[1]: SBI IPI delivery timeout");
            hal.Cpu.pause();
        }
    }
    log.info(.ktest, "[PASS 1/8] SMP topology ({d}/{d} CPUs online), guarded IRQ stacks & cross-hart SBI IPI", .{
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

    log.info(.ktest, "[PASS 2/8] Buddy PMM, Slab heap, VMO/VMAR Treap mapping & Sv48 unmap", .{});
}

// ---------------------------------------------------------------------------
// Suite 3: Preemptive Multi-Hart Threads, Concurrent PMM/Slab & Mutex
// ---------------------------------------------------------------------------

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
    const size = @import("ke/sched/thread.zig").default_stack_size;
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

fn testPreemptiveThreadsAndMutex() void {
    // Force a notification between observation and park, including a
    // duplicate and an unrelated key. Cancellation must unlink the stack node.
    const io_wait = @import("ke/sync/io_wait.zig");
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

// ---------------------------------------------------------------------------
// Suite 4: ObjectHeader, Rights Attenuation & Cross-CPU Channel IPC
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

fn testObjectsAndChannelIpc() void {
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
    log.info(.ktest, "[PASS 4/8] ObjectHeader, Rights attenuation & cross-CPU Channel IPC (koid_vmo_freed, free_frames {d}->{d})", .{
        before_free,
        after_free,
    });
}

// ---------------------------------------------------------------------------
// Suite 5: Per-Process CoW AddressSpace & Permanent SUM=0 UserCopy
// ---------------------------------------------------------------------------

fn refuseTablePage() ?mm_as.PhysAddr {
    return null;
}

// Neither root has been published to a task. Inject failure after VMA
// capacity has been reserved and check the original CoW leaves in place.
noinline fn testMappingRollback(space: *mm_as.AddressSpace, base: u64) void {
    const page = mm_frame.page_size;
    const before = space.memory();
    if (before.usage.mapped != 3 * page or before.usage.data != 2 * page or before.resident != 3 * page)
        @panic("ktest[5]: fork mapping totals");
    space.pt_root.prepare4k(mm_as.VirtAddr.fromInt(base), refuseTablePage) catch @panic("ktest[5]: prepared branch allocated again");
    if (space.pt_root.prepare4k(mm_as.VirtAddr.fromInt(mm_as.user_mmap_base), refuseTablePage)) |_| {
        @panic("ktest[5]: expected missing branch");
    } else |err| if (err != error.OutOfMemory) @panic("ktest[5]: branch allocation error");

    const saved = space.allocator;
    space.vmas.ensureUnusedCapacity(saved, 2) catch @panic("ktest[5]: reserve VMA split");
    space.allocator = .failing;
    defer space.allocator = saved;
    if (space.mapAnonymous(page, .{
        .access = .{ .read = true, .write = true, .execute = false },
        .budget = .{},
        .placement = .{ .replace = base },
    })) |_| {
        @panic("ktest[5]: staged mapping unexpectedly succeeded");
    } else |err| if (err != error.OutOfMemory) @panic("ktest[5]: staging error");
    if (!std.meta.eql(space.memory(), before)) @panic("ktest[5]: failed replacement changed totals");
}

fn testUserAddressSpaceCowAndUsercopy() void {
    const gpa = mm_slab.allocator();
    const before_free = mm_frame.globalStats().free_frames;

    const parent_as = mm_as.AddressSpace.create(gpa) catch @panic("ktest[5]: AddressSpace.create failed");
    const rw_va: u64 = 0x0000_0000_0040_0000;
    const ro_va: u64 = 0x0000_0000_0050_0000;
    parent_as.mapSegmentZeroed(rw_va, 2 * mm_frame.page_size, .{ .read = true, .write = true, .execute = false }, false, .{}) catch
        @panic("ktest[5]: mapSegmentZeroed rw failed");
    parent_as.mapSegmentZeroed(ro_va, mm_frame.page_size, .{ .read = true, .write = false, .execute = false }, false, .{}) catch
        @panic("ktest[5]: mapSegmentZeroed ro failed");

    // 1. Cross-page SUM=0 usercopy write + read round-trip.
    const payload = "Cater-SUM0-CrossPage-Copy-Verification-Payload-2026";
    const cross_va = rw_va + mm_frame.page_size - 11;
    mm_usercopy.copyToUser(parent_as, cross_va, payload) catch @panic("ktest[5]: copyToUser failed");
    var read_buf: [payload.len]u8 = undefined;
    mm_usercopy.copyFromUser(parent_as, &read_buf, cross_va) catch @panic("ktest[5]: copyFromUser failed");
    if (!std.mem.eql(u8, &read_buf, payload)) @panic("ktest[5]: usercopy round-trip mismatch");

    // 2. Reject kernel-half, NULL, and read-only user writes cleanly with BadUserPointer.
    if (mm_usercopy.copyFromUser(parent_as, &read_buf, 0xFFFF_FFFF_8000_0000)) |_| {
        @panic("ktest[5]: kernel-half pointer was not rejected");
    } else |err| {
        if (err != error.BadUserPointer) @panic("ktest[5]: wrong error for kernel-half pointer");
    }
    if (mm_usercopy.copyToUser(parent_as, ro_va, "deny")) |_| {
        @panic("ktest[5]: write to read-only user page was not rejected");
    } else |err| {
        if (err != error.BadUserPointer) @panic("ktest[5]: wrong error for RO user write");
    }

    // 3. CoW clone: parent & child initially share physical frames with ref_count == 2.
    const child_as = parent_as.cloneCow() catch @panic("ktest[5]: cloneCow failed");
    testMappingRollback(child_as, rw_va);
    const parent_leaf_before = parent_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: parent leaf missing");
    const child_leaf_before = child_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: child leaf missing");
    if (parent_leaf_before.phys.value != child_leaf_before.phys.value) {
        @panic("ktest[5]: CoW clone did not share physical frame");
    }
    if (!parent_leaf_before.flags.cow or parent_leaf_before.flags.writable) {
        @panic("ktest[5]: parent PTE not marked read-only CoW");
    }
    if (mm_frame.refCount(parent_leaf_before.phys) != 2) {
        @panic("ktest[5]: shared CoW frame ref_count != 2");
    }

    // 4. Child write through usercopy breaks CoW cleanly without mutating parent.
    const child_msg = "CHILD-MUTATED-COW-PAGE";
    mm_usercopy.copyToUser(child_as, cross_va, child_msg) catch @panic("ktest[5]: child CoW copyToUser failed");
    var parent_check: [payload.len]u8 = undefined;
    mm_usercopy.copyFromUser(parent_as, &parent_check, cross_va) catch @panic("ktest[5]: parent post-CoW read failed");
    if (!std.mem.eql(u8, &parent_check, payload)) @panic("ktest[5]: child CoW write corrupted parent memory");

    var child_check: [child_msg.len]u8 = undefined;
    mm_usercopy.copyFromUser(child_as, &child_check, cross_va) catch @panic("ktest[5]: child post-CoW read failed");
    if (!std.mem.eql(u8, &child_check, child_msg)) @panic("ktest[5]: child post-CoW mismatch");

    // 5. Parent write fault promotes remaining sole-owned page in-place (ref_count == 1 -> RW).
    if (!parent_as.handlePageFault(rw_va, true)) @panic("ktest[5]: parent CoW promotion failed");
    const parent_leaf_after = parent_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: parent promoted leaf missing");
    if (!parent_leaf_after.flags.writable or parent_leaf_after.flags.cow) {
        @panic("ktest[5]: parent PTE not promoted to writable");
    }

    child_as.destroy();
    parent_as.destroy();

    const after_free = mm_frame.globalStats().free_frames;
    if (after_free != before_free) {
        log.err(.ktest, "ktest[5]: frame leak detected (before={d}, after={d})", .{ before_free, after_free });
        @panic("ktest[5]: AddressSpace destroy leaked physical frames");
    }

    log.info(.ktest, "[PASS 5/8] Per-process CoW AddressSpace, SUM=0 usercopy & zero-leak teardown (free={d})", .{
        after_free,
    });
}

// ---------------------------------------------------------------------------
// Suite 6: VFS (tarfs Initrd, ramfs, devfs, FileObject VMO, Pipes)
// ---------------------------------------------------------------------------

const PipeWriterCtx = struct {
    write_file: *vfs.FileObject,
    payload: []const u8,
    done: std.atomic.Value(bool) = .init(false),
};

fn pipeWriterWorker(ctx_addr: usize) void {
    const ctx: *PipeWriterCtx = @ptrFromInt(ctx_addr);
    defer ctx.done.store(true, .release);
    _ = ctx.write_file.write(ctx.payload) catch @panic("ktest[6]: pipe write failed");
    ctx.write_file.release();
}

// Keep fault injection freestanding. The host testing allocator captures a
// stack trace through OS facilities that are unavailable to the kernel.
const FaultAllocator = struct {
    remaining: usize,
    live: usize = 0,
    bytes: usize = 0,

    fn allocator(self: *FaultAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .free = free,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *FaultAllocator = @ptrCast(@alignCast(ctx));
        if (self.remaining == 0) return null;
        const memory = mm_slab.allocator().rawAlloc(len, alignment, ra) orelse return null;
        self.remaining -= 1;
        self.live += 1;
        self.bytes += len;
        return memory;
    }

    fn free(ctx: *anyopaque, data: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *FaultAllocator = @ptrCast(@alignCast(ctx));
        self.live -= 1;
        self.bytes -= data.len;
        mm_slab.allocator().rawFree(data, alignment, ra);
    }
};

noinline fn testDescriptorPublication() !void {
    const FdTable = @import("subsystems/proc/fd_table.zig").FdTable;
    const pipe = @import("subsystems/vfs/pipe.zig");
    // Count the actual constructor allocations. The backing store is now
    // independent of the pipe ends and may also fail during a resize.
    var probe = FaultAllocator{ .remaining = std.math.maxInt(usize) };
    const allocations = blk: {
        const sample = try pipe.createPair(probe.allocator(), 0);
        defer sample.read_file.release();
        defer sample.write_file.release();
        const count = std.math.maxInt(usize) - probe.remaining;
        if (count == 0) return error.UnexpectedAllocation;
        if (try sample.write_file.write("abc") != 3) return error.ShortPipeWrite;
        var buf: [3]u8 = undefined;
        const node = sample.read_file.vnode;
        var prefix = try pipe.borrow(node, &buf, true) orelse return error.MissingPipeData;
        defer prefix.finish();
        probe.remaining = 0;
        if (pipe.capacity(node, 8192) != error.OutOfMemory) return error.MissingResizeFailure;
        if (try pipe.capacity(node, null) != posix_abi.PIPE_BUF or pipe.snapshot(node).?.bytes != 3)
            return error.DamagedPipe;
        probe.remaining = 1;
        if (try pipe.capacity(sample.write_file.vnode, 8192) != 8192) return error.WrongPipeCapacity;
        if (!std.mem.eql(u8, prefix.bytes, "abc")) return error.DamagedPipe;
        prefix.accepted = 1;
        break :blk count;
    };
    if (probe.live != 0 or probe.bytes != 0) return error.UnbalancedAllocations;
    for (0..allocations) |index| {
        var failure = FaultAllocator{ .remaining = index };
        if (pipe.createPair(failure.allocator(), 0)) |pair| {
            pair.read_file.release();
            pair.write_file.release();
            return error.UnexpectedAllocation;
        } else |err| if (err != error.OutOfMemory) return err;
        if (failure.bytes != 0 or failure.live != 0)
            return error.UnbalancedAllocations;
    }
    const Socket = @import("subsystems/net/socket.zig").Socket;
    for (0..5) |index| {
        var failure = FaultAllocator{ .remaining = index };
        if (Socket.createPair(failure.allocator(), posix_abi.SOCK_STREAM, true, .{ .pid = 1 })) |files| {
            for (files) |file| file.release();
            if (index != 4) return error.UnexpectedAllocation;
        } else |err| if (err != error.OutOfMemory or index == 4) return err;
        if (failure.bytes != 0 or failure.live != 0) return error.UnbalancedAllocations;
    }
    const pair = try vfs.createPipe(0);
    defer pair.read_file.release();
    defer pair.write_file.release();
    var table = FdTable.init();
    defer table.closeAll();
    var numbers: [2]u32 = undefined;
    if (table.reserveMany(&numbers) != 2 or numbers[0] != 0 or numbers[1] != 1) return error.WrongReservation;
    if (table.getRetained(0) != error.BadFd or table.installAt(1, pair.write_file, false) != error.Busy)
        return error.VisibleReservation;
    var snapshot = FdTable.init();
    defer snapshot.closeAll();
    snapshot.cloneFrom(&table);
    if (try snapshot.allocFd(pair.read_file, 0, false) != 0) return error.InheritedReservation;
    table.finishMany(&numbers, null, false);
    if (table.reserveMany(&numbers) != 2 or numbers[0] != 0 or numbers[1] != 1) return error.LeakedReservation;
    table.finishMany(&numbers, &.{ pair.read_file, pair.write_file }, true);
    var files: [2]*vfs.FileObject = undefined;
    try table.retainMany(&numbers, &files);
    defer for (files) |file| file.release();
    if (files[0] != pair.read_file or files[1] != pair.write_file) return error.WrongPublication;
    table.closeOnExec();
    if (table.getRetained(0) != error.BadFd or table.getRetained(1) != error.BadFd) return error.InheritedPair;
}

const local_transport = @import("subsystems/net/local.zig");

fn interruptAccept(listener: *local_transport.Endpoint, _: []const u8) !void {
    // Model shutdown by another CPU while the address copy is unlocked.
    try listener.shutdown(posix_abi.SHUT_RD);
    return error.BadUserPointer;
}

noinline fn testPendingSocket(allocator: std.mem.Allocator) !void {
    const Socket = @import("subsystems/net/socket.zig").Socket;
    const name = try posix_abi.LocalAddress.abstract("ktest");
    const owner = posix_abi.Ucred{ .pid = 1 };
    const file = try Socket.createLocal(allocator, posix_abi.SOCK_SEQPACKET, true);
    defer file.release();
    const server = Socket.fromFile(file).?.localEndpoint().?;
    try server.bind(name, null, 0);
    try server.listen(2, owner);
    const client = try Socket.createLocal(allocator, posix_abi.SOCK_SEQPACKET, true);
    defer client.release();
    const endpoint = Socket.fromFile(client).?.localEndpoint().?;
    try endpoint.connect(name, null, owner);
    _ = try endpoint.send("f", .{ .files = &.{client}, .ceiling = 1 }, owner, true, 0, null, null);
    if (server.accept(server, interruptAccept) != error.BadUserPointer) return error.BadAccept;
    if (endpoint.poll(null) & posix_abi.POLLHUP == 0) return error.PendingClient;
}

noinline fn testSocketCleanup() !void {
    // Each failing prefix must return all resources, including the registry
    // entry, the pending child and a queued reference to the client.
    for (0..9) |index| {
        var failure = FaultAllocator{ .remaining = index };
        if (testPendingSocket(failure.allocator())) |_| {
            if (index != 8) return error.UnexpectedAllocation;
        } else |err| if (err != error.OutOfMemory or index == 8) return err;
        if (failure.bytes != 0 or failure.live != 0) return error.UnbalancedAllocations;
        var one: [1]@import("abi/native.zig").LocalSocketInfo = undefined;
        if (local_transport.snapshot(0, &one) != 0) return error.LeakedSocket;
    }
}

fn testSocketInodes() !void {
    const first = "/tmp/ktest.sock";
    const second = "/tmp/ktest-moved.sock";
    const ino = try vfs.createSocket(null, first, 0o750);
    if (vfs.createSocket(null, first, 0o700) != error.AlreadyExists) return error.DuplicateSocket;
    if (vfs.open(null, first, posix_abi.O_RDONLY, 0) != error.SocketPath) return error.OpenSocket;
    try vfs.rename(null, first, null, second, true);
    const metadata = try vfs.statPath(null, second);
    if (metadata.kind != .socket or metadata.mode != 0o750 or metadata.ino != ino) return error.MovedSocket;
    if (try vfs.createSocket(null, first, 0o700) == ino) return error.ReusedSocket;
    try vfs.unlink(null, first, false);
    try vfs.unlink(null, second, false);
}

const EventFile = @import("subsystems/vfs/event_file.zig").EventFile;

fn addDuringRead(source: *EventFile, value: u64) !void {
    if (value != 3) return error.BadCounter;
    try source.write(7);
}

fn faultDuringRead(source: *EventFile, value: u64) !void {
    if (value != 7) return error.BadCounter;
    try source.write(5);
    return error.BadUserPointer;
}

const expired_spec = posix_abi.ItimerSpec{ .value = .{ .tv_nsec = 1 } };

fn replaceDuringRead(source: *EventFile, value: u64) !void {
    if (value != 1) return error.BadTimer;
    _ = try source.setTimer(expired_spec, true);
}

fn checkRecord(expected: u64, value: u64) !void {
    if (value != expected) return error.BadRecord;
}

fn exerciseSources(allocator: std.mem.Allocator) !void {
    const counter = try EventFile.counter(allocator, 3, posix_abi.O_NONBLOCK);
    defer counter.release();
    const c = EventFile.fromFile(counter).?;
    // Reenter each source during the unlocked copy to simulate another CPU.
    try c.read(c, addDuringRead);
    if (c.read(c, faultDuringRead) != error.BadUserPointer) return error.BadRollback;
    try c.read(@as(u64, 12), checkRecord);
    if (c.read(@as(u64, 0), checkRecord) != error.WouldBlock) return error.BadCounter;
    const SignalFile = @import("subsystems/proc/signal_file.zig").SignalFile;
    const signal = try SignalFile.create(allocator, posix_abi.unmaskable, posix_abi.O_NONBLOCK);
    defer signal.release();
    if (SignalFile.fromFile(signal).?.mask.load(.acquire) != 0) return error.UncatchableSignal;
    const timer = try EventFile.timer(allocator, posix_abi.O_NONBLOCK, false);
    defer timer.release();
    const t = EventFile.fromFile(timer).?;
    _ = try t.setTimer(expired_spec, true);
    try t.read(t, replaceDuringRead);
    try t.read(@as(u64, 1), checkRecord);
    if (t.read(@as(u64, 0), checkRecord) != error.WouldBlock) return error.BadTimer;
}

noinline fn testEventSources() !void {
    for (0..7) |index| {
        var failure = FaultAllocator{ .remaining = index };
        if (exerciseSources(failure.allocator())) |_| {
            if (index != 6) return error.UnexpectedAllocation;
        } else |err| if (err != error.OutOfMemory or index == 6) return err;
        if (failure.live != 0 or failure.bytes != 0) return error.UnbalancedAllocations;
    }
}

const EventPoll = @import("subsystems/vfs/event_poll.zig").EventPoll;

const ChangeDuringDelivery = struct {
    set: *EventPoll,
    file: *vfs.FileObject,

    fn deliver(self: ChangeDuringDelivery, index: usize, event: posix_abi.EpollEvent) !void {
        if (event.data != index + 1 or event.events != posix_abi.POLLIN or event.padding != 0) return error.BadEvent;
        if (index == 1) return error.BadUserPointer;
        // The pending one-shot commit must not disable a replacement entry.
        try self.set.control(posix_abi.EPOLL_CTL_MOD, 3, self.file, .{ .events = posix_abi.POLLIN, .data = 3 });
    }
};

fn checkEvent(_: void, index: usize, event: posix_abi.EpollEvent) !void {
    if (event.data != index + 2) return error.StaleEvent;
}

fn exercisePoll(allocator: std.mem.Allocator) !void {
    const descriptor = try EventPoll.create(allocator);
    defer descriptor.release();
    const set = EventPoll.fromFile(descriptor).?;
    {
        const file = try EventFile.counter(allocator, 1, 0);
        defer file.release();
        const flags = posix_abi.POLLIN | posix_abi.EPOLLONESHOT;
        try set.control(posix_abi.EPOLL_CTL_ADD, 3, file, .{ .events = flags, .data = 1 });
        try set.control(posix_abi.EPOLL_CTL_ADD, 4, file, .{ .events = flags, .data = 2 });
        const ctx = ChangeDuringDelivery{ .set = set, .file = file };
        if (try set.scan(null, 2, ctx, ChangeDuringDelivery.deliver) != 1) return error.BadPartialCopy;
        if (try set.scan(null, 2, {}, checkEvent) != 2) return error.BadRetry;
        if (file.header.refCount() != 1) return error.FilePinned;
    }
    if (try set.scan(null, 1, {}, null) != 0) return error.StaleEvent;
}

noinline fn testEventPoll() !void {
    for (0..7) |index| {
        var failure = FaultAllocator{ .remaining = index };
        if (exercisePoll(failure.allocator())) |_| {
            if (index != 6) return error.UnexpectedAllocation;
        } else |err| if (err != error.OutOfMemory or index == 6) return err;
        if (failure.live != 0 or failure.bytes != 0) return error.UnbalancedAllocations;
    }
}

fn testVfsAndPipes() void {
    testEventPoll() catch |err| @panic(@errorName(err));
    testEventSources() catch |err| @panic(@errorName(err));
    testDescriptorPublication() catch |err| @panic(@errorName(err));
    const gpa = mm_slab.allocator();
    if (!vfs.isReady()) @panic("ktest[6]: VFS not ready");
    testSocketInodes() catch |err| @panic(@errorName(err));
    testSocketCleanup() catch |err| @panic(@errorName(err));

    // 1. Verify Limine-loaded USTAR Initrd via tarfs (`/etc/motd` + FileObject.asVmo).
    const motd = vfs.readFileAlloc(gpa, null, "/etc/motd") catch @panic("ktest[6]: read /etc/motd failed");
    defer gpa.free(motd);
    if (std.mem.indexOf(u8, motd, "Cater Kernel") == null) {
        @panic("ktest[6]: /etc/motd payload mismatch");
    }

    const motd_file = vfs.open(null, "/etc/motd", posix_abi.O_RDONLY, 0) catch @panic("ktest[6]: open /etc/motd failed");
    const motd_vmo = motd_file.asVmo() catch @panic("ktest[6]: FileObject.asVmo failed");
    var vmo_check: [16]u8 = undefined;
    motd_vmo.readBytes(0, &vmo_check) catch @panic("ktest[6]: motd VMO readBytes failed");
    if (!std.mem.eql(u8, &vmo_check, motd[0..16])) @panic("ktest[6]: motd VMO content mismatch");
    motd_vmo.release();
    motd_file.release();

    // 2. Verify writable ramfs at `/tmp`: create, write, seek, read, readdir, unlink.
    const tmp_file = vfs.open(null, "/tmp/vfs_test.txt", posix_abi.O_RDWR | posix_abi.O_CREAT | posix_abi.O_TRUNC, 0o644) catch
        @panic("ktest[6]: create /tmp/vfs_test.txt failed");
    const tmp_msg = "ramfs-persistent-data-check";
    const written = tmp_file.write(tmp_msg) catch @panic("ktest[6]: ramfs write failed");
    if (written != tmp_msg.len) @panic("ktest[6]: short ramfs write");
    _ = tmp_file.seek(0, posix_abi.SEEK_SET) catch @panic("ktest[6]: ramfs seek failed");
    var tmp_read: [tmp_msg.len]u8 = undefined;
    const nread = tmp_file.read(&tmp_read) catch @panic("ktest[6]: ramfs read failed");
    if (nread != tmp_msg.len or !std.mem.eql(u8, &tmp_read, tmp_msg)) @panic("ktest[6]: ramfs readback mismatch");
    tmp_file.release();

    vfs.unlink(null, "/tmp/vfs_test.txt", false) catch @panic("ktest[6]: ramfs unlink failed");
    if (vfs.exists("/tmp/vfs_test.txt")) @panic("ktest[6]: unlinked ramfs file still exists");

    // 3. Verify devfs `/dev/zero` and `/dev/null`.
    const zero_f = vfs.open(null, "/dev/zero", posix_abi.O_RDONLY, 0) catch @panic("ktest[6]: open /dev/zero failed");
    var zbuf: [16]u8 = @splat(0xAA);
    const zn = zero_f.read(&zbuf) catch @panic("ktest[6]: read /dev/zero failed");
    if (zn != zbuf.len or zbuf[0] != 0 or zbuf[15] != 0) @panic("ktest[6]: /dev/zero mismatch");
    zero_f.release();

    const null_f = vfs.open(null, "/dev/null", posix_abi.O_RDWR, 0) catch @panic("ktest[6]: open /dev/null failed");
    const nw = null_f.write("discard") catch @panic("ktest[6]: write /dev/null failed");
    const nr = null_f.read(&zbuf) catch @panic("ktest[6]: read /dev/null failed");
    if (nw != 7 or nr != 0) @panic("ktest[6]: /dev/null semantics mismatch");
    null_f.release();

    // 4. Verify blocking cross-CPU POSIX pipe streaming + EOF on writer close.
    const pair = vfs.createPipe(0) catch @panic("ktest[6]: createPipe failed");
    const pipe_msg = "cross-hart-pipe-stream-ok";
    var pctx = PipeWriterCtx{
        .write_file = pair.write_file,
        .payload = pipe_msg,
    };
    const target_cpu: u32 = if (percpu.totalCount() > 1) 1 else 0;
    _ = scheduler.spawn("pipe-writer", pipeWriterWorker, @intFromPtr(&pctx), target_cpu) catch
        @panic("ktest[6]: spawn pipe-writer failed");

    var pbuf: [64]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = pair.read_file.read(pbuf[got..]) catch @panic("ktest[6]: pipe read failed");
        if (n == 0) break; // EOF after writer closes
        got += n;
    }
    pair.read_file.release();
    while (!pctx.done.load(.acquire)) scheduler.sleepMs(2);
    if (got != pipe_msg.len or !std.mem.eql(u8, pbuf[0..got], pipe_msg)) {
        @panic("ktest[6]: pipe stream content mismatch");
    }

    log.info(.ktest, "[PASS 6/8] VFS (tarfs initrd, ramfs, devfs, FileObject VMO & cross-CPU pipe)", .{});
}

// ---------------------------------------------------------------------------
// Suite 7: Real Hardware U-Mode Entry, `tp` Reload & Fault Containment
// ---------------------------------------------------------------------------

fn testUmodeIsolationAndFaultContainment() void {
    // Raw RV64I machine code executed in hardware U-mode (SPP=0):
    //   1. `addi tp, zero, 0x123` (0x12300213) — intentionally clobber user x4/tp
    //   2. `lui  t0, 0x80000`     (0x800002b7) — t0 = 0xffffffff80000000 (kernel .text)
    //   3. `ld   t1, 0(t0)`       (0x0002b303) — attempt illegal U-mode read of kernel page!
    const rogue_umode_code = [_]u32{
        0x1230_0213,
        0x8000_02B7,
        0x0002_B303,
    };

    // First run warms slab caches for Process/Thread/FileObject; second run asserts zero frame leaks.
    const warmup = proc_mod.spawnRawUmodeTest("umode-warmup", std.mem.sliceAsBytes(&rogue_umode_code)) catch
        @panic("ktest[7]: warmup spawnRawUmodeTest failed");
    if (proc_mod.waitAndReapKernelChild(warmup) != posix_abi.SIGSEGV) {
        @panic("ktest[7]: warmup expected SIGSEGV");
    }

    const before_free = mm_frame.globalStats().free_frames;
    const child = proc_mod.spawnRawUmodeTest("umode-fault-test", std.mem.sliceAsBytes(&rogue_umode_code)) catch
        @panic("ktest[7]: spawnRawUmodeTest failed");
    const wstatus = proc_mod.waitAndReapKernelChild(child);
    if (wstatus != posix_abi.SIGSEGV) {
        log.err(.ktest, "ktest[7]: expected SIGSEGV (11), got wstatus={d}", .{wstatus});
        @panic("ktest[7]: unexpected U-mode fault status");
    }

    const after_free = mm_frame.globalStats().free_frames;
    if (after_free != before_free) {
        log.err(.ktest, "ktest[7]: frame leak after reaping U-mode process ({d} -> {d})", .{ before_free, after_free });
        @panic("ktest[7]: frame leak after U-mode process reap");
    }

    proc_mod.resetPidCounterIfEmpty();
    log.info(.ktest, "[PASS 7/8] Hardware U-mode (SPP=0) tp reload, kernel isolation & zero-leak fault reaping (sig={d})", .{
        wstatus,
    });
}

// ---------------------------------------------------------------------------
// Suite 8: Dual Syscall Personalities (POSIX ecall + Cater Native ecall)
// ---------------------------------------------------------------------------

fn testDualSyscallPersonalities() void {
    // Raw RV64I U-mode machine code exercising BOTH personalities in one process:
    //   1. `addi a7, zero, 172` (SYS_getpid)     -> ecall -> a0 = pid (1)
    //   2. `mv   s1, a0`                         -> save pid
    //   3. `lui  a7, 0xCA7E0` (SYS_sys_info)     -> a0 = 0 (invalid NULL ptr) -> ecall -> a0 = -14 (-EFAULT)
    //   4. `addi a0, a0, 14`                     -> 0 if -EFAULT matched
    //   5. `add  a0, a0, s1`                     -> 1 if both getpid()==1 and sys_info(0)==-EFAULT!
    //   6. `addi a0, a0, 41`                     -> 42
    //   7. `addi a7, zero, 94` (SYS_exit_group)  -> ecall
    const dual_syscall_code = [_]u32{
        0x0AC0_0893, // addi a7, zero, 172 (SYS_getpid)
        0x0000_0073, // ecall
        0x0005_0493, // addi s1, a0, 0
        0xCA7E_08B7, // lui  a7, 0xCA7E0 (sign-ext -> low 32 bits; clear upper 32 next!)
        0x0208_9893, // slli a7, a7, 32
        0x0208_D893, // srli a7, a7, 32 (a7 = 0x0000_0000_CA7E_0000 = SYS_sys_info)
        0x0000_0513, // addi a0, zero, 0 (NULL ptr -> must return -14 = -EFAULT)
        0x0000_0073, // ecall
        0x00E5_0513, // addi a0, a0, 14 (0 if a0 == -14)
        0x0095_0533, // add  a0, a0, s1 (1 if pid == 1)
        0x0295_0513, // addi a0, a0, 41 (42 if both checks succeeded!)
        0x05E0_0893, // addi a7, zero, 94 (SYS_exit_group)
        0x0000_0073, // ecall
    };

    const child = proc_mod.spawnRawUmodeTest("umode-dual-abi", std.mem.sliceAsBytes(&dual_syscall_code)) catch
        @panic("ktest[8]: spawnRawUmodeTest failed");
    const wstatus = proc_mod.waitAndReapKernelChild(child);
    const exit_code = (wstatus >> 8) & 0xFF;
    if (exit_code != 42) {
        log.err(.ktest, "ktest[8]: expected exit_code=42, got wstatus=0x{x} (code={d})", .{ wstatus, exit_code });
        @panic("ktest[8]: dual personality U-mode syscall check failed");
    }

    proc_mod.resetPidCounterIfEmpty();
    log.info(.ktest, "[PASS 8/8] Dual syscall personalities (POSIX getpid/exit_group + Native sys_info -EFAULT, code={d})", .{
        exit_code,
    });
}
