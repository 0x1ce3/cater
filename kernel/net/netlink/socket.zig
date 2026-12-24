//! Layer 3 unicast NETLINK_ROUTE transport. The rank-4 lock protects port
//! ownership and reply queues. A retained file pins the endpoint through
//! capture, formatting and usercopy, all of which run outside the lock.

const std = @import("std");
const abi = @import("cater_abi").posix;
const nl = @import("cater_abi").netlink;
const io_wait = @import("../../core/sched/io_wait.zig");
const time = @import("../../core/time.zig");
const IrqSpinLock = @import("../../core/sync/spinlock.zig").IrqSpinLock;
const Reply = @import("link_messages.zig").Reply;
const Tables = @import("../status.zig").Tables;
const service = @import("rtnetlink.zig");
const net = @import("../mod.zig");

var lock = IrqSpinLock.init(.ipc_channel);
var bindings: std.DoublyLinkedList = .{};
var next_auto: u32 = 0xffffffff;

fn inUse(port: u32) bool {
    var node = bindings.first;
    while (node) |item| : (node = item.next) {
        const ep: *Endpoint = @fieldParentPtr("binding", item);
        if (ep.port == port) return true;
    }
    return false;
}

/// A socket's aliases share one port and one bounded FIFO of transactions.
pub const Endpoint = struct {
    kind: u32,
    allocator: std.mem.Allocator,
    binding: std.DoublyLinkedList.Node = .{},
    port: u32 = 0,
    queue: [4]*Reply = undefined,
    head: usize = 0,
    count: usize = 0,
    reading: bool = false,

    fn assign(self: *Endpoint, requested: u32, pid: u32) !u32 {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (self.port != 0) {
            if (requested != 0 and requested != self.port) return error.InvalidArgument;
            return self.port;
        }
        var port = requested;
        if (port != 0) {
            if (inUse(port)) return error.AddressInUse;
        } else {
            // Linux prefers the process ID for its first socket. Further
            // sockets must be distinct, including those opened by threads.
            port = pid;
            while (port == 0 or inUse(port)) {
                port = next_auto;
                next_auto -%= 1;
                if (next_auto < 0x80000000) next_auto = 0xffffffff;
            }
        }
        self.port = port;
        bindings.append(&self.binding);
        return port;
    }

    /// Select a local address. Multicast subscriptions require notifications.
    pub fn bind(self: *Endpoint, address: nl.Address, pid: u32) !void {
        if (address.groups != 0) return error.GroupDenied;
        _ = try self.assign(address.port, pid);
    }

    /// Kernel unicast is the implicit peer of a new routing socket.
    pub fn connect(self: *Endpoint, address: nl.Address, pid: u32) !void {
        if (address.groups != 0) return error.GroupDenied;
        if (address.port != 0) return error.ConnectionRefused;
        _ = try self.assign(0, pid);
    }

    /// Report zero until a bind, connect or first send assigns a port.
    pub fn addressOf(self: *Endpoint, peer: bool) nl.Address {
        const guard = lock.lock();
        defer lock.unlock(guard);
        return .{ .port = if (peer) 0 else self.port };
    }

    /// Reserve no visible queue space until all records are complete.
    pub fn send(self: *Endpoint, pid: u32, target: nl.Address, bytes: []const u8) !usize {
        if (target.groups != 0) return error.GroupDenied;
        if (target.port != 0) return error.ConnectionRefused;
        if (bytes.len > service.max_request) return error.MessageTooLarge;
        const port = try self.assign(0, pid);
        const response = try self.allocator.create(Reply);
        var queued = false;
        defer if (!queued) self.allocator.destroy(response);
        response.* = .{ .port = port };
        {
            // A full neighbor snapshot need not occupy a preemptible
            // syscall stack or survive until the application reads it.
            const tables = try self.allocator.create(Tables);
            defer self.allocator.destroy(tables);
            net.snapshotTables(tables);
            try service.process(bytes, tables, response);
        }
        if (response.count == 0) return bytes.len;
        {
            const guard = lock.lock();
            defer lock.unlock(guard);
            if (self.count == self.queue.len) return error.NoBufferSpace;
            self.queue[(self.head + self.count) % self.queue.len] = response;
            self.count += 1;
            queued = true;
        }
        io_wait.notifyEvents(self, abi.POLLIN);
        return bytes.len;
    }

    /// Observe readiness across dup, fork and epoll registrations.
    pub fn poll(self: *Endpoint, waiter: ?*io_wait.Waiter) u16 {
        if (waiter) |w| w.watch(self);
        const guard = lock.lock();
        defer lock.unlock(guard);
        var ready: u16 = 0;
        if (self.count != 0 and !self.reading) ready |= abi.POLLIN;
        if (self.count != self.queue.len) ready |= abi.POLLOUT;
        return ready;
    }

    /// Keep the same head after a peek or an incomplete copy to userspace.
    pub fn receive(self: *Endpoint, peek: bool, no_wait: bool, timeout_us: u64, context: anytype, comptime deliver: anytype) !usize {
        const limit = if (timeout_us == 0) std.math.maxInt(u64) else time.uptimeUs() +| timeout_us;
        const reply = while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            if (!no_wait) waiter.watch(self);
            defer waiter.cancel();
            const guard = lock.lock();
            if (self.count != 0 and !self.reading) {
                const response = self.queue[self.head];
                self.reading = true;
                lock.unlock(guard);
                break response;
            }
            lock.unlock(guard);
            if (no_wait or time.uptimeUs() >= limit) return error.WouldBlock;
            try waiter.waitInterruptible(limit);
        };
        var consume = false;
        defer self.finish(reply, consume);
        const packet = reply.current();
        try deliver(context, packet);
        consume = !peek;
        return packet.len;
    }

    fn finish(self: *Endpoint, reply: *Reply, consume: bool) void {
        const guard = lock.lock();
        self.reading = false;
        if (consume) reply.next += 1;
        const retired = reply.next == reply.count;
        const full = self.count == self.queue.len;
        if (retired) {
            self.head = (self.head + 1) % self.queue.len;
            self.count -= 1;
        }
        lock.unlock(guard);
        if (retired) self.allocator.destroy(reply);
        io_wait.notifyEvents(self, if (retired and full) abi.POLLOUT else 0);
    }

    /// Final close can run under an object lock. No operation retains the
    /// endpoint at this point, so queued replies need no sleepable lock.
    pub fn release(self: *Endpoint) void {
        const guard = lock.lock();
        if (self.port != 0) bindings.remove(&self.binding);
        lock.unlock(guard);
        std.debug.assert(!self.reading);
        for (0..self.count) |i| self.allocator.destroy(self.queue[(self.head + i) % self.queue.len]);
    }
};
