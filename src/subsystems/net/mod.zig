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

    fn leaseTimer(arg: usize) void {
        const self: *Interface = @ptrFromInt(arg);
        while (true) {
            self.lock.lock();
            const len = self.stack.tick(time.uptimeUs(), &self.tx);
            if (!self.failed and len > 0) self.transmit(len) catch {
                log.err(.net, "DHCP transmission failed", .{});
            };
            const failed = self.failed;
            self.lock.unlock();
            if (failed) return;
            scheduler.sleepMs(250);
        }
    }

    fn worker(arg: usize) void {
        const self: *Interface = @ptrFromInt(arg);
        _ = scheduler.spawn("dhcp", leaseTimer, arg, 0) catch {
            self.lock.lock();
            self.failed = true;
            self.lock.unlock();
            log.err(.net, "Cannot start DHCP worker", .{});
            return;
        };
        while (true) {
            self.waitForWork();
            while (self.drain() catch {
                log.err(.net, "Stopped processing packets after a device failure", .{});
                return;
            }) scheduler.yield();
        }
    }
};

/// Publishes the interface before the BSP enables the IRQ. DHCP runs in thread context.
pub fn start(device: net.Device, allocator: std.mem.Allocator) !void {
    const iface = try allocator.create(Interface);
    errdefer allocator.destroy(iface);
    iface.* = .{
        .device = device,
        .stack = .{ .mac = device.mac, .client_state = .{ .xid = std.mem.readInt(u32, device.mac[2..6], .big) } },
    };
    _ = try scheduler.spawn("net-rx", Interface.worker, @intFromPtr(iface), 0);
    primary.store(iface, .release);
    log.info(.net, "eth0 up, requesting an IPv4 lease", .{});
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
pub fn snapshot() error{ NoDevice, IoError }!native.NetConfig {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    const lease = iface.stack.client_state.lease;
    return .{
        .dns = if (lease) |l| l.dns else 0,
        .lease_seconds = if (lease) |l| @intCast(((l.expires -| time.uptimeUs()) + 999999) / 1_000_000) else 0,
        .info = .{
            .mac = iface.device.mac,
            .address = iface.stack.address,
            .gateway = iface.stack.gateway,
            .prefix_len = @popCount(iface.stack.mask),
            .rx_frames = iface.received,
            .tx_frames = iface.sent,
            .interrupts = iface.interrupts.load(.monotonic),
        },
    };
}

const ExchangeError = error{ NoDevice, IoError, Busy, InvalidAddress, InvalidSize, TimedOut, WouldBlock };

/// Runs a bounded ARP/ICMP exchange and reports wire time after ARP.
pub fn ping(target: u32) ExchangeError!u64 {
    return exchange(target, 0, &.{}, 0);
}

/// The caller owns the bounce buffer throughout the synchronous exchange.
pub fn udpExchange(target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!usize {
    if (port == 0 or size > buffer.len) return error.InvalidSize;
    return @intCast(try exchange(target, port, buffer, size));
}

// The worker timestamps replies independently of the calling CPU's tick.
// The pending slot stays reserved while the caller sleeps without locks.
fn exchange(target: u32, port: u16, buffer: []u8, size: usize) ExchangeError!u64 {
    const iface = primary.load(.acquire) orelse return error.NoDevice;
    iface.lock.lock();
    defer iface.lock.unlock();
    if (iface.failed) return error.IoError;
    if (iface.stack.address == 0) return error.WouldBlock;
    const start_us = time.uptimeUs();
    const len = if (port == 0)
        try iface.stack.begin(target, start_us, &iface.tx)
    else
        try iface.stack.beginUdp(target, port, buffer[0..size], start_us, &iface.tx);
    defer iface.stack.finish();
    try iface.transmit(len);
    while (true) {
        iface.lock.unlock();
        scheduler.sleepMs(1);
        iface.lock.lock();
        if (iface.failed) return error.IoError;
        const probe = iface.stack.pending.?;
        if (probe.invalidated) return error.WouldBlock;
        if (probe.rtt_us) |us| {
            if (port == 0) return us;
            if (probe.size > buffer.len) return error.InvalidSize;
            @memcpy(buffer[0..probe.size], iface.stack.payload[0..probe.size]);
            return probe.size;
        }
        if (time.uptimeUs() -| start_us >= timeout_us) return error.TimedOut;
    }
}
