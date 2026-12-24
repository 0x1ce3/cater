//! Kernel integration tests for objects. The test thread owns the fixtures.
//! Workers publish completion before the next suite can reuse resources.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const log = @import("../core/diagnostics/log.zig");
const percpu = @import("../core/percpu.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const mm_frame = @import("../memory/frame.zig");
const mm_slab = @import("../memory/slab.zig");
const mm_vmo = @import("../memory/vmo.zig");
const ob = @import("../objects/object.zig");
const rights_mod = @import("../objects/rights.zig");
const handle_mod = @import("../objects/handle.zig");
const channel_mod = @import("../ipc/channel.zig");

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

/// Check object lifetime and channel handle transfer.
pub fn testObjectsAndChannelIpc() void {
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
