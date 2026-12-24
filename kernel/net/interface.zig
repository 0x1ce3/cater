//! Layer 3 link inventory and locked interface state. The BSP publishes
//! the immutable device array once. Workers serialize packet processing,
//! routing and port tables with a single sleepable mutex.

const io_wait = @import("../core/sched/io_wait.zig");
const std = @import("std");
const native = @import("cater_abi").native;
const posix = @import("cater_abi").posix;
const net = @import("../drivers/net/device.zig");
const time = @import("../core/time.zig");
const Mutex = @import("../core/sched/mutex.zig").Mutex;
const IrqSpinLock = @import("../core/sync/spinlock.zig").IrqSpinLock;
const WaitQueue = @import("../core/sched/wait_queue.zig").WaitQueue;
const Stack = @import("ipv4/mod.zig").Stack;
const Stack6 = @import("ipv6/mod.zig").Stack;
const streams = @import("tcp/table.zig");
const TcpFlow = streams.Flow;
const udp = @import("udp/mod.zig");

const links = @import("cater_abi").net_link;
const routes = @import("route.zig");

// The boot CPU publishes this immutable inventory only after every worker
// has a stable home. Protocol state and both families' shared tables are
// serialized by one sleepable mutex. IRQ dispatch never takes that lock.
/// Device inventory and per-family transport tables.
pub const Network = struct {
    lock: Mutex = .{},
    interfaces: [links.capacity]*Interface = undefined,
    count: usize = 0,
    udp4: udp.Table = .{ .notify = io_wait.notify },
    udp6: @import("udp/udp6.zig").Table = .{ .notify = io_wait.notify },
    tcp4: streams.Table,
    tcp6: streams.Table,

    /// Borrow the stable interface array.
    pub fn all(self: *const Network) []const *Interface {
        return self.interfaces[0..self.count];
    }

    // A connected datagram retains the selected link, even on networks
    // with identical addresses. The primary stack also serves loopback.
    /// Resolve a pinned endpoint to its owner.
    pub fn owner(self: *const Network, index: u32) *Interface {
        return self.interfaces[links.slotForIndex(index) orelse 0];
    }

    /// Find a physical adapter by index.
    pub fn hardware(self: *const Network, index: u32) ?*Interface {
        const slot = links.slotForIndex(index) orelse return null;
        if (slot >= self.count or self.interfaces[slot].device == null) return null;
        return self.interfaces[slot];
    }

    /// Select a route under the network mutex.
    pub fn select(self: *Network, fixed: u32, source: streams.Ip, target: streams.Ip) !*Interface {
        var candidates: [links.capacity]routes.Link = undefined;
        var count: usize = 0;
        for (self.all()) |iface| {
            if (iface.device == null) continue;
            if (iface.failed) {
                if (iface.index == fixed) return error.IoError;
                continue;
            }
            candidates[count] = .{
                .index = iface.index,
                .address = iface.stack.address,
                .mask = iface.stack.mask,
                .gateway = iface.stack.gateway,
                .ipv6 = &iface.stack6.config.info,
            };
            count += 1;
        }
        const id = try routes.select(candidates[0..count], fixed, source, target);
        const iface = self.interfaces[links.slotForIndex(id).?];
        if (iface.failed) return error.IoError;
        return iface;
    }
};

var registry = std.atomic.Value(?*Network).init(null);

/// Install all interfaces before enabling interrupts on their devices.
pub fn publish(network: *Network) void {
    registry.store(network, .release);
}

/// The published inventory lives until poweroff.
pub fn inventory() ?*Network {
    return registry.load(.acquire);
}

/// The first interface also provides loopback on machines without NICs.
pub fn first() ?*Interface {
    const network = registry.load(.acquire) orelse return null;
    return network.interfaces[0];
}

/// Look up a real hardware link without borrowing configuration data.
pub fn present(index: u32) bool {
    const network = registry.load(.acquire) orelse return false;
    return index == links.loopback or network.hardware(index) != null;
}

/// Borrow the owner for a datagram operation already holding the
/// shared network mutex. A worker may only change routes under this lock.
pub fn selectLocked(fixed: u32, source: streams.Ip, target: streams.Ip) !*Interface {
    const network = registry.load(.acquire) orelse return error.NoDevice;
    return network.select(fixed, source, target);
}

/// Compare assigned addresses, most-specific routes and default gateways
/// under the same mutex that protects the eventual port allocation.
pub fn lockRoute(fixed: u32, source: streams.Ip, target: streams.Ip) !*Interface {
    const network = registry.load(.acquire) orelse return error.NoDevice;
    network.lock.lock();
    errdefer network.lock.unlock();
    return network.select(fixed, source, target);
}

/// Default datagram and probe timeout in microseconds.
pub const timeout_us = 1_000_000;

/// One physical link, its local route and both protocol stacks.
pub const Interface = struct {
    index: u32,
    device: ?net.Device,
    allocator: std.mem.Allocator,
    stack: Stack,
    stack6: Stack6,
    lock: *Mutex,
    rx: net.Frame = undefined,
    tx: net.Frame = undefined,
    received: u64 = 0,
    sent: u64 = 0,
    received_bytes: u64 = 0,
    sent_bytes: u64 = 0,
    rx_multicast: u64 = 0,
    failed: bool = false,

    event_lock: IrqSpinLock = IrqSpinLock.init(.ipc_channel),
    waiters: WaitQueue = .{},
    pending: bool = false,
    interrupts: std.atomic.Value(u64) = .init(0),

    /// Wake the receive worker from thread or interrupt context.
    pub fn signal(self: *Interface) void {
        const guard = self.event_lock.lock();
        self.pending = true;
        _ = self.waiters.wakeOne();
        self.event_lock.unlock(guard);
    }

    /// Block until a latched event arrives.
    pub fn waitForWork(self: *Interface) void {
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

    /// Subscribe under the predicate lock. No spinlock crosses the mutex
    /// release or reacquisition, and a notification in between stays latched.
    pub fn waitUntil(self: *Interface, key: *const anyopaque, deadline: u64) error{Interrupted}!void {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(key);
        self.lock.unlock();
        const result = waiter.waitInterruptible(deadline);
        waiter.cancel();
        self.lock.lock();
        return result;
    }

    /// Notify both protocol stacks while holding the network mutex.
    pub fn fail(self: *Interface) void {
        if (!self.failed) {
            self.failed = true;
            self.stack.wakeAll();
            self.stack6.wakeAll();
        }
    }

    /// Dispatch host-local replies before handing a frame to Ethernet.
    pub fn transmit(self: *Interface, len: usize) net.Error!void {
        if (len == 0) return;
        const ipv6 = len >= 14 and std.mem.readInt(u16, self.tx[12..14], .big) == 0x86dd;
        if (ipv6) {
            if (self.stack6.dispatchLocal(&self.tx, len, &self.rx, time.uptimeUs())) return;
        } else if (self.stack.dispatchLocal(&self.tx, len, &self.rx, time.uptimeUs())) return;
        const device = self.device orelse return error.IoError;
        errdefer self.fail();
        try device.send(self.tx[0..len]);
        if (ipv6) self.stack6.config.info.tx +%= 1;
        self.sent +%= 1;
        self.sent_bytes +%= len;
    }

    /// Process a bounded receive batch.
    pub fn drain(self: *Interface) net.Error!bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.failed) return error.IoError;
        errdefer self.fail();
        // Bound each pass so other CPUs can still query or use the interface.
        for (0..16) |_| {
            const n = try self.device.?.receive(&self.rx) orelse return false;
            self.received +%= 1;
            self.received_bytes +%= n;
            if (n >= 6 and self.rx[0] & 1 != 0 and !std.mem.allEqual(u8, self.rx[0..6], 0xff))
                self.rx_multicast +%= 1;
            const len = if (n >= 14 and std.mem.readInt(u16, self.rx[12..14], .big) == 0x86dd)
                self.stack6.receive(self.rx[0..n], time.uptimeUs(), &self.tx)
            else
                self.stack.receive(self.rx[0..n], time.uptimeUs(), &self.tx);
            if (len > 0) try self.transmit(len);
        }
        return true;
    }

    /// Send a prepared segment under the interface mutex. The scratch frame belongs to this interface.
    pub fn sendTcp(self: *Interface, flow: *const TcpFlow, size: usize) net.Error!void {
        if (size == 0) return;
        const len = switch (flow.target) {
            .v4 => self.stack.wrapTcp(flow, size, &self.tx),
            .v6 => self.stack6.wrapTcp(flow, size, &self.tx),
        };
        try self.transmit(len);
    }

    /// Borrow the matching table under the network mutex.
    pub fn connections(self: *Interface, target: streams.Ip) *streams.Table {
        return if (target == .v6) self.stack6.connections else self.stack.connections;
    }
};

/// Lock the common transport tables even if the default adapter is down.
pub fn lockInterface() !*Interface {
    const iface = first() orelse return error.NoDevice;
    iface.lock.lock();
    return iface;
}
