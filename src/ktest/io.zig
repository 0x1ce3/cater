//! Kernel integration tests for io. The test thread owns the fixtures.
//! Workers publish completion before the next suite can reuse resources.

const std = @import("std");
const log = @import("../ke/log.zig");
const percpu = @import("../ke/percpu.zig");
const scheduler = @import("../ke/sched/scheduler.zig");
const mm_slab = @import("../mm/slab.zig");
const vfs = @import("../subsystems/vfs/mod.zig");
const posix_abi = @import("../abi/posix.zig");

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
    const FdTable = @import("../subsystems/proc/fd_table.zig").FdTable;
    const pipe = @import("../subsystems/vfs/pipe.zig");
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
    const Socket = @import("../subsystems/net/socket.zig").Socket;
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

const local_transport = @import("../subsystems/net/local.zig");

fn interruptAccept(listener: *local_transport.Endpoint, _: []const u8) !void {
    // Model shutdown by another CPU while the address copy is unlocked.
    try listener.shutdown(posix_abi.SHUT_RD);
    return error.BadUserPointer;
}

noinline fn testPendingSocket(allocator: std.mem.Allocator) !void {
    const Socket = @import("../subsystems/net/socket.zig").Socket;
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
        var one: [1]@import("../abi/native.zig").LocalSocketInfo = undefined;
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
    try vfs.unlinkSocket(null, second, ino);
    // ext2 can immediately reuse the freed inode. Cleanup by a stale
    // endpoint must still leave the replacement at this pathname intact.
    const replacement = try vfs.createSocket(null, second, 0o600);
    if (replacement == ino) return error.ReusedSocket;
    if (vfs.unlinkSocket(null, second, ino) != error.NotFound) return error.StaleSocket;
    try vfs.unlinkSocket(null, second, replacement);
}

const EventFile = @import("../subsystems/vfs/event_file.zig").EventFile;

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
    const SignalFile = @import("../subsystems/proc/signal_file.zig").SignalFile;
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

const EventPoll = @import("../subsystems/vfs/event_poll.zig").EventPoll;

const ChangeDuringDelivery = struct {
    set: *EventPoll,
    file: *vfs.FileObject,

    fn deliver(self: ChangeDuringDelivery, index: usize, event: posix_abi.EpollEvent) !void {
        if (event.data != index + 1 or event.events != posix_abi.POLLIN or (@hasField(posix_abi.EpollEvent, "padding") and event.padding != 0)) return error.BadEvent;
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

/// Exercise descriptor rollback, events, local sockets, files and pipes.
pub fn testVfsAndPipes() void {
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

    // 2. Verify writable volatile ext2 at `/tmp`: create, write, seek, read, readdir, unlink.
    const tmp_file = vfs.open(null, "/tmp/vfs_test.txt", posix_abi.O_RDWR | posix_abi.O_CREAT | posix_abi.O_TRUNC, 0o644) catch
        @panic("ktest[6]: create /tmp/vfs_test.txt failed");
    const tmp_msg = "volatile-ext2-data-check";
    const written = tmp_file.write(tmp_msg) catch @panic("ktest[6]: volatile ext2 write failed");
    if (written != tmp_msg.len) @panic("ktest[6]: short volatile ext2 write");
    _ = tmp_file.seek(0, posix_abi.SEEK_SET) catch @panic("ktest[6]: volatile ext2 seek failed");
    var tmp_read: [tmp_msg.len]u8 = undefined;
    const nread = tmp_file.read(&tmp_read) catch @panic("ktest[6]: volatile ext2 read failed");
    if (nread != tmp_msg.len or !std.mem.eql(u8, &tmp_read, tmp_msg)) @panic("ktest[6]: volatile ext2 readback mismatch");
    tmp_file.release();

    vfs.unlink(null, "/tmp/vfs_test.txt", false) catch @panic("ktest[6]: volatile ext2 unlink failed");
    if (vfs.exists("/tmp/vfs_test.txt")) @panic("ktest[6]: unlinked volatile ext2 file still exists");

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

    log.info(.ktest, "[PASS 6/8] VFS (tarfs initrd, volatile ext2, devfs, FileObject VMO & cross-CPU pipe)", .{});
}
