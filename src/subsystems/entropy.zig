//! Layer 3 entropy service. One rank-3 lock protects the device and unread
//! bytes. No user access or sleep occurs under it. Only an empty, scrubbed
//! buffer can be returned to the device. IRQs merely invalidate wait scans.

const std = @import("std");
const rng = @import("../drivers/entropy/device.zig");
const IrqController = @import("../drivers/irq/controller.zig").IrqController;
const IrqSpinLock = @import("../ke/sync/spinlock.zig").IrqSpinLock;
const io_wait = @import("../ke/sync/io_wait.zig");
const time = @import("../ke/time.zig");
const scheduler = @import("../ke/sched/scheduler.zig");
const Cpu = @import("../hal/hal.zig").Cpu;
const posix = @import("../abi/posix.zig");

const Stream = struct {
    device: rng.Device,
    unread: []u8 = &.{},
    failed: bool = false,

    fn ready(self: *Stream) rng.Error!bool {
        if (self.failed) return error.IoError;
        if (self.unread.len != 0) return true;
        errdefer self.failed = true;
        self.unread = try self.device.collect() orelse return false;
        if (self.unread.len == 0) return error.IoError;
        return true;
    }

    fn take(self: *Stream, out: []u8) rng.Error!usize {
        if (!try self.ready()) return 0;
        const n = @min(out.len, self.unread.len);
        @memcpy(out[0..n], self.unread[0..n]);
        std.crypto.secureZero(u8, self.unread[0..n]);
        self.unread = self.unread[n..];
        if (self.unread.len == 0) self.device.request();
        return n;
    }
};

var lock = IrqSpinLock.init(.object_handle);
var source: ?Stream = null;

/// Publish the boot device before enabling interrupts and posting the buffer.
pub fn start(device: rng.Device, controller: IrqController, hart_id: u32) void {
    const guard = lock.lock();
    defer lock.unlock(guard);
    std.debug.assert(source == null);
    source = .{ .device = device };
    controller.enableIrq(hart_id, device.irq, 1, .entropy);
    device.request();
}

/// Report whether device nodes and AT_RANDOM should be exposed.
pub fn present() bool {
    const guard = lock.lock();
    defer lock.unlock(guard);
    return source != null;
}

/// A shared PCI interrupt can also belong to the network interface.
pub fn handleIrq(irq: u32) bool {
    {
        const guard = lock.lock();
        defer lock.unlock(guard);
        const stream = source orelse return false;
        if (irq != stream.device.irq) return false;
        stream.device.acknowledge();
    }
    io_wait.notify(&source);
    return true;
}

/// Sampling does not consume bytes. Register first to catch a racing IRQ.
pub fn poll(waiter: ?*io_wait.Waiter) u16 {
    if (waiter) |w| w.watch(&source);
    const guard = lock.lock();
    defer lock.unlock(guard);
    const stream = if (source) |*s| s else return posix.POLLERR;
    return if (stream.ready() catch return posix.POLLERR) posix.POLLIN else 0;
}

/// A read never substitutes predictable bytes when hardware is unavailable.
pub const Error = rng.Error || error{ NoDevice, WouldBlock, Interrupted, TimedOut };

/// Device files accept short reads. Small blocking getrandom requests and
/// startup blocks span as many completions as necessary.
pub const Mode = enum { stream, nonblocking, exact, startup };

fn tryRead(out: []u8) Error!usize {
    const guard = lock.lock();
    defer lock.unlock(guard);
    const stream = if (source) |*s| s else return error.NoDevice;
    return stream.take(out);
}

fn readChunk(out: []u8, mode: Mode, deadline: u64) Error!usize {
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        defer waiter.cancel();
        if (mode != .nonblocking) waiter.watch(&source);
        const n = try tryRead(out);
        if (n != 0) return n;
        if (mode == .nonblocking) return error.WouldBlock;
        // On timeout the original transfer still owns the DMA buffer.
        // A later call can collect it safely without reposting the request.
        if (time.uptimeUs() >= deadline) return error.TimedOut;
        if (scheduler.currentThread().is_idle) {
            // The initial exec runs on the BSP before idle can park.
            Cpu.pause();
        } else if (mode == .startup) {
            waiter.wait(deadline);
        } else try waiter.waitInterruptible(deadline);
    }
}

/// Copy into private kernel storage only, without holding a caller's spinlock.
pub fn read(out: []u8, mode: Mode) Error!usize {
    const deadline = time.uptimeUs() +| 3_000_000;
    var total: usize = 0;
    while (total < out.len) {
        total += readChunk(out[total..], mode, deadline) catch |err| {
            if (total != 0 and mode != .startup) return total;
            return err;
        };
        if (mode == .stream or mode == .nonblocking) break;
    }
    return total;
}

test "entropy stream consumes each byte once, scrubs it, reposts once and latches faults" {
    const Fake = struct {
        requests: usize = 0,
        data: [4]u8 = .{ 7, 6, 5, 0xaa },
        fn request(ctx: *anyopaque) void {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            f.requests += 1;
        }
        fn collect(ctx: *anyopaque) rng.Error!?[]u8 {
            const f: *@This() = @ptrCast(@alignCast(ctx));
            return switch (f.requests) {
                0 => null,
                1 => f.data[0..3],
                else => error.IoError,
            };
        }
        fn ack(_: *anyopaque) void {}
    };
    const t = std.testing;
    var fake: Fake = .{};
    var stream = Stream{ .device = .{
        .irq = 1,
        .context = &fake,
        .ops = &.{ .request = Fake.request, .collect = Fake.collect, .acknowledge = Fake.ack },
    } };
    var out: [4]u8 = @splat(0xbb);
    try t.expect(!try stream.ready());
    stream.device.request();
    try t.expect(try stream.ready());
    try t.expectEqual(1, try stream.take(out[0..1]));
    try t.expectEqual(1, fake.requests);
    try t.expectEqual(2, try stream.take(out[1..]));
    try t.expectEqualSlices(u8, &.{ 7, 6, 5, 0xbb }, &out);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0xaa }, &fake.data);
    try t.expectEqual(2, fake.requests);
    try t.expectError(error.IoError, stream.ready());
    fake.requests = 1;
    try t.expectError(error.IoError, stream.take(&out));
}
