//! Layer 3 network service. The BSP publishes one permanent interface.
//! The IRQ top half only acknowledges and signals a rank-4 wait queue.
//! Thread context serializes protocol state and DMA rings under a mutex.

const std = @import("std");
const native = @import("../../abi/native.zig");
const net = @import("../../drivers/net/device.zig");
const log = @import("../../ke/log.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const time = @import("../../ke/time.zig");
const Mutex = @import("../../ke/sync/mutex.zig").Mutex;
const IrqSpinLock = @import("../../ke/sync/spinlock.zig").IrqSpinLock;
const WaitQueue = @import("../../ke/sync/wait_queue.zig").WaitQueue;
const Stack = @import("ipv4.zig").Stack;

var primary = std.atomic.Value(?*Interface).init(null);
const timeout_us = 1_000_000;

const Interface = struct {
    device: net.Device,
    stack: Stack,
    lock: Mutex = .{},
    rx: net.Frame = undefined,
    tx: net.Frame = undefined,
    received: u64 = 0,
    sent: u64 = 0,
    failed: bool = false,

    event_lock: IrqSpinLock = IrqSpinLock.init(.ipc_channel),
    waiters: WaitQueue = .{},
    pending: bool = true,
    interrupts: std.atomic.Value(u64) = .init(0),

    fn waitForWork(self: *Interface) void {
        while (true) {
            const guard = self.event_lock.lock();
            if (self.pending) {
                self.pending = false;
                self.event_lock.unlock(guard);
                return;
            }
            self.waiters.sleepLocked(&self.event_lock, guard);
        }
    }

    fn transmit(self: *Interface, len: usize) net.Error!void {
        errdefer self.failed = true;
        try self.device.send(self.tx[0..len]);
        self.sent +%= 1;
    }

    fn drain(self: *Interface) net.Error!bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.failed) return error.IoError;
        errdefer self.failed = true;
        // Bound each pass so other CPUs can still query or use the interface.
        for (0..16) |_| {
            const n = try self.device.receive(&self.rx) orelse return false;
            self.received +%= 1;
            const len = self.stack.receive(self.rx[0..n], time.uptimeUs(), &self.tx);
            if (len > 0) try self.transmit(len);
        }
        return true;
    }

    fn worker(arg: usize) void {
        const self: *Interface = @ptrFromInt(arg);
        while (true) {
            self.waitForWork();
            while (self.drain() catch {
                log.err(.net, "Stopped processing packets after a device failure", .{});
                return;
            }) scheduler.yield();
        }
    }
};

/// Initializes the QEMU user-network address before the BSP enables the IRQ.
pub fn start(device: net.Device, allocator: std.mem.Allocator) !void {
    const iface = try allocator.create(Interface);
    errdefer allocator.destroy(iface);
    iface.* = .{
        .device = device,
        .stack = .{ .mac = device.mac, .address = 0x0a00020f, .gateway = 0x0a000202 },
    };
    _ = try scheduler.spawn("net-rx", Interface.worker, @intFromPtr(iface), 0);
    primary.store(iface, .release);
    log.info(.net, "eth0 up at 10.0.2.15/24, gateway 10.0.2.2", .{});
}

/// Signals the worker once for any number of completions before it runs.
pub fn handleIrq(irq: u32) bool {
    const iface = primary.load(.acquire) orelse return false;
    if (irq != iface.device.irq) return false;
    iface.device.acknowledge();
    _ = iface.interrupts.fetchAdd(1, .monotonic);
    const guard = iface.event_lock.lock();
    iface.pending = true;
    _ = iface.waiters.wakeOne();
    iface.event_lock.unlock(guard);
    return true;
}

/// Returns a consistent copy of the interface configuration and counters.
pub fn snapshot() error{ NoDevice, IoError }!native.NetInfo {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    return .{
        .mac = iface.device.mac,
        .address = iface.stack.address,
        .gateway = iface.stack.gateway,
        .prefix_len = 24,
        .rx_frames = iface.received,
        .tx_frames = iface.sent,
        .interrupts = iface.interrupts.load(.monotonic),
    };
}

/// Runs a bounded ARP/ICMP exchange. No lock is held while the caller sleeps.
/// The worker timestamps the reply independently of the calling CPU's tick.
pub fn ping(target: u32) error{ NoDevice, IoError, Busy, InvalidAddress, TimedOut }!u64 {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    const start_us = time.uptimeUs();
    const len = try iface.stack.begin(target, start_us, &iface.tx);
    defer iface.stack.finish();
    try iface.transmit(len);
    while (true) {
        iface.lock.unlock();
        scheduler.sleepMs(1);
        iface.lock.lock();
        if (iface.failed) return error.IoError;
        if (iface.stack.result()) |us| return us;
        if (time.uptimeUs() -| start_us >= timeout_us) return error.TimedOut;
    }
}
