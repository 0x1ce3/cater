//! Layer 3 datagram open descriptions shared by both Internet families.
//! Calls pin the socket file across the unlocked user copy. Only final
//! release runs without the interface mutex and it publishes an atomic flag.
const std = @import("std");
const native = @import("../../abi/native.zig");
const posix = @import("../../abi/posix.zig");
const time = @import("../../ke/time.zig");
const io_wait = @import("../../ke/sync/io_wait.zig");
const net = @import("mod.zig");
const groups = @import("ip_group.zig");
const ip_address = @import("ip_address.zig");
const udp6 = @import("udp6.zig");
const Interface = net.Interface;
const lockInterface = net.lockInterface;
const timeout_us = net.timeout_us;

/// One UDP file description. The interface mutex guards the lazy binding.
/// Callers retain the file across waits and across the unlocked copy to user.
pub fn File(comptime v6: bool) type {
    const udp = if (v6) udp6 else @import("udp.zig");
    const Settings = if (v6) udp6.Settings else groups.Settings;
    return struct {
        const Datagram = @This();
        endpoint: ?*udp.Endpoint = null,
        unbound: Settings = .{},

        fn settings(self: *Datagram) *Settings {
            return if (self.endpoint) |ep| &ep.settings else &self.unbound;
        }

        /// Snapshot scalar options and the outgoing multicast interface.
        pub fn groupSettings(self: *Datagram) !Settings {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            return self.settings().*;
        }

        /// Serialize port reuse changes with the complete bind conflict check.
        pub fn setGroupOption(self: *Datagram, level: u64, name: u64, value: i32) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            try self.settings().set(level, name, value);
        }

        /// An empty request restores automatic route selection.
        pub fn setGroupInterface(self: *Datagram, request: groups.Interface) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const bound_ip = if (self.endpoint) |ep| ep.local.ip else 0;
            self.settings().output = if (request.index == 0 and request.address == 0) .{} else try request.select(iface.stack.address, bound_ip);
        }

        /// Join and leave before or after binding. A subscription reserves
        /// storage but never assigns a source port or changes an existing bind.
        pub fn membership(self: *Datagram, address: u32, request: groups.Interface, join: bool) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            if (!groups.multicast(address)) return error.InvalidArgument;
            const selected = try request.select(iface.stack.address, 0);
            try self.updateMembership(iface, &iface.stack.ports, address, selected.index, join);
        }

        fn updateMembership(self: *Datagram, iface: *Interface, ports: *udp.Table, address: if (v6) udp6.Ip else u32, index: i32, join: bool) !void {
            if (join) {
                if (self.endpoint == null) self.endpoint = try ports.reserve(iface.allocator, self.unbound);
                try self.endpoint.?.memberships.join(address, index);
            } else {
                const ep = self.endpoint orelse return error.AddressNotAvailable;
                try ep.memberships.leave(address, index);
                if (ep.local.port == 0 and ep.memberships.count == 0) {
                    self.unbound = ep.settings;
                    self.endpoint = null;
                    io_wait.notify(ep);
                    ep.release();
                    ports.reap(iface.allocator);
                }
            }
            io_wait.notify(self);
        }

        /// Membership slots and socket scalars share the bind mutex. User
        /// memory has already been copied when these methods are called.
        pub fn option6(self: *Datagram, level: u64, name: u64, value: ?i32) !?i32 {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const opts = self.settings();
            if (level == posix.SOL_SOCKET and name == posix.SO_REUSEADDR) {
                if (value) |v| opts.reuse = v != 0;
                return @intFromBool(opts.reuse);
            }
            if (level != posix.IPPROTO_IPV6) return null;
            switch (name) {
                posix.IPV6_V6ONLY => {
                    if (value) |v| {
                        if (v != 1 or (self.endpoint != null and self.endpoint.?.local.port != 0)) return error.InvalidArgument;
                    }
                    return 1;
                },
                posix.IPV6_MTU => {
                    if (value != null) return error.InvalidArgument;
                    const ep = self.endpoint orelse return error.NotConnected;
                    const peer = ep.peer orelse return error.NotConnected;
                    return if (iface.stack6.config.owns(peer.ip)) 1500 else iface.stack6.config.info.mtu;
                },
                posix.IPV6_MULTICAST_IF => {
                    if (value) |v| {
                        if (v < 0 or v > native.loopback_index or (v == native.ethernet_index and iface.device == null)) return error.NoDevice;
                        opts.index = @intCast(v);
                    }
                    return @intCast(opts.index);
                },
                posix.IPV6_MULTICAST_HOPS => {
                    if (value) |v| opts.hops = if (v == -1) 1 else std.math.cast(u8, v) orelse return error.InvalidArgument;
                    return opts.hops;
                },
                posix.IPV6_MULTICAST_LOOP, posix.IPV6_MULTICAST_ALL => {
                    const flag = if (name == posix.IPV6_MULTICAST_LOOP) &opts.loop else &opts.all;
                    if (value) |v| flag.* = (std.math.cast(u1, v) orelse return error.InvalidArgument) != 0;
                    return @intFromBool(flag.*);
                },
                else => return null,
            }
        }

        /// A group may be joined before the first bind without allocating a port.
        pub fn membership6(self: *Datagram, request: posix.Ipv6Mreq, join: bool) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const address = request.ipv6mr_multiaddr;
            const scope = address.bytes[1] & 15;
            if (!address.isMulticast() or scope == 0 or scope == 15) return error.InvalidArgument;
            const index: u32 = if (request.ipv6mr_interface != 0) request.ipv6mr_interface else if (scope == 1 or iface.device == null)
                native.loopback_index
            else
                native.ethernet_index;
            if (index > native.loopback_index or (index == native.ethernet_index and (iface.device == null or scope == 1))) return error.NoDevice;
            try self.updateMembership(iface, &iface.stack6.ports, address, @intCast(index), join);
        }

        fn attach(self: *Datagram, iface: *Interface, address: udp.Address) !*udp.Endpoint {
            const stack = &iface.stack;
            const ep = if (v6)
                try iface.stack6.ports.bindSocket(iface.allocator, self.endpoint, self.unbound, address, &iface.stack6.config, 0)
            else
                try stack.ports.bindSocket(iface.allocator, self.endpoint, self.unbound, address, .{ .interface = stack.address, .mask = stack.mask }, stack.nativePort());
            self.endpoint = ep;
            io_wait.notify(self);
            return ep;
        }

        fn bound(self: *Datagram, iface: *Interface) !*udp.Endpoint {
            if (self.endpoint) |ep| {
                if (ep.local.port != 0) return ep;
            }
            return self.attach(iface, if (v6) .{} else .{ .ip = 0, .port = 0 });
        }

        /// Binds once. Port zero selects an ephemeral port on this interface.
        pub fn bind(self: *Datagram, address: udp.Address) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            if (v6 and address.ip.isLinkLocal() and address.scope == 0) return error.InvalidArgument;
            const local = if (v6) try address.normalize(if (iface.device != null and address.ip.bytes[1] & 15 != 1) native.ethernet_index else native.loopback_index) else address;
            _ = try self.attach(iface, local);
        }

        /// Set the default peer atomically. Disconnect keeps the local port.
        pub fn connect(self: *Datagram, target: ?udp.Address) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            defer if (self.endpoint) |ep| io_wait.notify(ep);
            if (v6) {
                if (target) |requested| {
                    const local = if (self.endpoint) |ep| ep.local else udp6.Address{};
                    const peer = try requested.normalize(if (requested.ip.isMulticast())
                        try udp6.selectIndex(requested, .{}, self.settings().*, iface.device != null)
                    else
                        local.scope);
                    _ = try iface.stack6.datagramPath(local, peer, self.settings().*, .{});
                    const ep = try self.bound(iface);
                    try ep.setPeer(peer);
                } else if (self.endpoint) |ep| try ep.setPeer(null);
                return;
            }
            if (target) |peer| {
                if (peer.port == 0) return error.InvalidAddress;
                const bound_ip = if (self.endpoint) |ep| ep.local.ip else 0;
                const stack = &iface.stack;
                if (try groups.route(stack.address, stack.mask, self.settings().*, bound_ip, peer.ip, .{}, 64) == null) {
                    if (stack.address == 0 and !stack.isLocal(peer.ip)) return error.WouldBlock;
                    try stack.validatePeer(peer);
                    _ = try ip_address.source(bound_ip, peer.ip, stack.address);
                }
                const ep = try self.bound(iface);
                try ep.setPeer(peer);
            } else if (self.endpoint) |ep| try ep.setPeer(null);
        }

        /// Read the shared default peer under the interface mutex.
        pub fn peerAddress(self: *Datagram) !udp.Address {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const ep = self.endpoint orelse return error.NotConnected;
            return ep.peer orelse error.NotConnected;
        }

        /// Drain buffered data after SHUT_RD and reject future writes after SHUT_WR.
        pub fn shutdown(self: *Datagram, how: u64) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const ep = self.endpoint orelse return error.NotConnected;
            if (ep.peer == null) return error.NotConnected;
            if (how != posix.SHUT_WR) ep.read_closed = true;
            if (how != posix.SHUT_RD) ep.write_closed = true;
            io_wait.notify(ep);
        }

        /// Reserve an error until SO_ERROR finishes copying it to the caller.
        pub fn takeError(self: *Datagram) ?anyerror {
            const iface = lockInterface() catch |err| return err;
            defer iface.lock.unlock();
            const ep = self.endpoint orelse return null;
            if (ep.reporting or !ep.takeRefusal()) return null;
            ep.reporting = true;
            return error.ConnectionRefused;
        }

        /// Restore a failed error copy without losing a newer refusal.
        pub fn finishError(self: *Datagram, success: bool) void {
            const iface = lockInterface() catch return;
            defer iface.lock.unlock();
            const ep = self.endpoint orelse return;
            if (!success and ep.reporting) {
                ep.refused = true;
                io_wait.notify(ep);
            }
            ep.reporting = false;
        }

        /// An unbound socket reports the wildcard address and port zero.
        pub fn localAddress(self: *Datagram) !udp.Address {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            if (self.endpoint) |ep| return ep.localAddress(if (v6) &iface.stack6.config else iface.stack.address);
            return if (v6) .{} else .{ .ip = 0, .port = 0 };
        }

        /// A zero-length packet is readable. A cold route needs an ARP reply
        /// or an expired retry interval before a nonblocking send can retry.
        pub fn poll(self: *Datagram, waiter: ?*io_wait.Waiter) u16 {
            const iface = lockInterface() catch return posix.POLLERR;
            defer iface.lock.unlock();
            if (waiter) |w| {
                w.watch(self);
                if (self.endpoint) |ep| w.watch(ep) else if (v6) w.watch(&iface.stack6) else w.watch(&iface.stack);
            }
            const ep = self.endpoint orelse return posix.POLLOUT;
            var ready: u16 = if (ep.peek() != null and !ep.reading) posix.POLLIN else 0;
            if (ep.refused) ready |= posix.POLLERR;
            if (ep.read_closed) ready |= posix.POLLIN | posix.POLLRDHUP;
            if (ep.read_closed and ep.write_closed) ready |= posix.POLLHUP;
            const routed = v6 or iface.stack.address != 0 or (if (ep.peer) |peer| iface.stack.isLocal(peer.ip) or groups.multicast(peer.ip) else true);
            if (routed and ep.writable(time.uptimeUs())) ready |= posix.POLLOUT;
            return ready;
        }

        /// A nonblocking ARP miss only sends a probe and leaves the payload with the caller.
        pub fn send(self: *Datagram, override: ?udp.Address, bytes: []const u8, options: udp.Transmit, dont_wait: bool) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            if (self.endpoint == null and override == null) return error.DestinationRequired;
            const ep = try self.bound(iface);
            if (ep.takeRefusal()) return error.ConnectionRefused;
            const peer = try ep.destination(override);
            if (v6) return send6(iface, ep, peer, bytes, options, dont_wait);
            if (iface.stack.address == 0 and !iface.stack.isLocal(peer.ip) and !groups.multicast(peer.ip) and peer.ip != 0xffffffff) return error.WouldBlock;
            const start_us = time.uptimeUs();
            const resolving = ep.resolving;
            const tx = try iface.stack.beginDatagram(ep, peer, bytes, options, dont_wait, start_us, &iface.tx);
            if (resolving != null and ep.resolving == null) io_wait.notify(ep);
            const arp_len = switch (tx) {
                .local => return,
                .packet => |len| return iface.transmit(len),
                .arp => |len| len,
            };
            if (dont_wait) {
                try iface.transmit(arp_len);
                return error.WouldBlock;
            }
            defer iface.stack.finish();
            try iface.transmit(arp_len);
            while (iface.stack.pending.?.sent_us == null) {
                if (iface.stack.pending.?.invalidated) return error.WouldBlock;
                if (time.uptimeUs() -| start_us >= timeout_us) return error.TimedOut;
                iface.waitUntil(&iface.stack.pending, start_us +| timeout_us) catch |err| {
                    // The network worker may already have transmitted this datagram.
                    if (iface.stack.pending.?.sent_us == null) return err;
                };
                if (iface.failed) return error.IoError;
            }
        }

        fn send6(iface: *Interface, ep: *udp6.Endpoint, peer: udp6.Address, bytes: []const u8, options: udp6.Transmit, dont_wait: bool) !void {
            const until = time.uptimeUs() +| 4 * timeout_us;
            while (true) {
                if (iface.failed) return error.IoError;
                const now = time.uptimeUs();
                if (now >= until) return error.TimedOut;
                if (ep.write_closed) return error.PeerClosed;
                const tx = try iface.stack6.beginDatagram(ep, peer, bytes, options, now, &iface.tx);
                switch (tx) {
                    .packet => |len| return iface.transmit(len),
                    .pending => {
                        if (dont_wait) return error.WouldBlock;
                        try iface.waitUntil(&iface.stack6.config.cache, @min(until, now +| 200_000));
                    },
                }
            }
        }

        /// Reserves exactly one packet. Failed payload or source address copies
        /// leave it in place. An in-flight reader pins the head against overflow.
        pub fn receive(self: *Datagram, peek: bool, dont_wait: bool, wait_us: u64, context: anytype, comptime deliver: anytype) !usize {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const ep = try self.bound(iface);
            if (ep.reading) return error.WouldBlock;
            ep.reading = true;
            defer {
                ep.reading = false;
                // Releasing a reservation can unblock a competing reader.
                // Only packet arrival represents new input for an edge watch.
                if (ep.peek() != null) io_wait.notifyEvents(ep, 0);
            }
            const start_us = time.uptimeUs();
            while (ep.peek() == null) {
                if (ep.takeRefusal()) return error.ConnectionRefused;
                if (ep.read_closed) return 0;
                if (dont_wait or (wait_us != 0 and time.uptimeUs() -| start_us >= wait_us)) return error.WouldBlock;
                try iface.waitUntil(ep, if (wait_us == 0) std.math.maxInt(u64) else start_us +| wait_us);
                if (iface.failed) return error.IoError;
            }
            const packet = ep.peek().?;
            const len = packet.len;
            ep.copying = true;
            defer ep.copying = false;
            {
                iface.lock.unlock();
                defer iface.lock.lock();
                try deliver(context, packet);
            }
            if (!peek) ep.pop();
            return len;
        }

        /// Publication is safe from a last close under a descriptor spinlock.
        pub fn release(self: *Datagram) void {
            if (self.endpoint) |ep| ep.release();
        }
    };
}
