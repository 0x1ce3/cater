//! Layer 3 datagram open descriptions shared by both Internet families.
//! Calls pin the socket file across the unlocked user copy. Only final
//! release runs without the network mutex and it publishes an atomic flag.
const std = @import("std");
const native = @import("cater_abi").native;
const posix = @import("cater_abi").posix;
const time = @import("../core/time.zig");
const io_wait = @import("../core/sched/io_wait.zig");
const routes = @import("route.zig");
const net = @import("interface.zig");
const groups = @import("ip_group.zig");
const ip_address = @import("ip_address.zig");
const udp6 = @import("udp/udp6.zig");
const Interface = net.Interface;
const lockInterface = net.lockInterface;
const timeout_us = net.timeout_us;

/// One UDP file description. The network mutex guards the lazy binding.
/// Callers retain the file across waits and across the unlocked copy to user.
pub fn File(comptime v6: bool) type {
    const udp = if (v6) udp6 else @import("udp/mod.zig");
    const Settings = if (v6) udp6.Settings else groups.Settings;
    return struct {
        const Datagram = @This();
        endpoint: ?*udp.Endpoint = null,
        unbound: Settings = .{},

        fn settings(self: *Datagram) *Settings {
            return if (self.endpoint) |ep| &ep.settings else &self.unbound;
        }

        /// A device choice affects conflict detection. Keep it stable while
        /// the socket owns a binding or group subscription.
        pub fn device(self: *Datagram, replacement: ?u32) !u32 {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            const opts = self.settings();
            if (replacement) |index| {
                if (index != 0 and !net.present(index)) return error.NoDevice;
                if (index != opts.device and self.endpoint != null) return error.InvalidArgument;
                opts.device = index;
            }
            return opts.device;
        }

        fn groupLink(self: *Datagram, request: groups.Interface, bound_ip: u32) !groups.Interface {
            const hint = if (request.address != 0) request.address else bound_ip;
            const index = std.math.cast(u32, request.index) orelse return error.NoDevice;
            const fixed = try routes.combine(self.settings().device, index);
            const iface = try net.selectLocked(fixed, .{ .v4 = hint }, .{ .v4 = 0 });
            var selected = request;
            selected.index = @intCast(fixed);
            return selected.select(iface.index, iface.stack.address, bound_ip);
        }

        fn local(self: *Datagram) udp.Address {
            return if (self.endpoint) |ep| ep.local else if (v6) .{} else .{ .ip = 0, .port = 0 };
        }

        // Compare active leases and RA prefixes under the shared port lock.
        // A sendto override can take a different route from a connected peer.
        fn egress(self: *Datagram, peer: udp.Address, options: udp.Transmit, connected: bool) !*Interface {
            const opts = self.settings().*;
            const bound_address = self.local();
            var fixed = opts.device;
            if (connected) {
                if (self.endpoint) |ep| fixed = try routes.combine(fixed, ep.connected_link);
            }
            if (v6) {
                fixed = try routes.combine(fixed, bound_address.scope);
                const hinted = if (peer.ip.scoped()) peer.scope else 0;
                const index = try routes.combine(hinted, options.index);
                fixed = try routes.combine(fixed, if (index == 0 and peer.ip.isMulticast()) opts.index else index);
                const source = if (options.source.isAny()) bound_address.ip else options.source;
                return net.selectLocked(fixed, .{ .v6 = source }, .{ .v6 = peer.ip });
            }
            var source = if (options.source != 0) options.source else bound_address.ip;
            var index = options.ifindex;
            if (groups.multicast(peer.ip) and options.source == 0 and index == 0) {
                index = opts.output.index;
                if (opts.output.address != 0) source = opts.output.address;
            }
            fixed = try routes.combine(fixed, std.math.cast(u32, index) orelse return error.NoDevice);
            return net.selectLocked(fixed, .{ .v4 = source }, .{ .v4 = peer.ip });
        }

        fn connectedLink(iface: *Interface, peer: udp.Address) u32 {
            const loopback = if (v6) peer.ip.isLoopback() else ip_address.loopback(peer.ip);
            return if (loopback) native.loopback_index else iface.index;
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
            self.settings().output = if (request.index == 0 and request.address == 0) .{} else try self.groupLink(request, bound_ip);
        }

        /// Join and leave before or after binding. A subscription reserves
        /// storage but never assigns a source port or changes an existing bind.
        pub fn membership(self: *Datagram, address: u32, request: groups.Interface, join: bool) !void {
            const iface = try lockInterface();
            defer iface.lock.unlock();
            if (!groups.multicast(address)) return error.InvalidArgument;
            const selected = try self.groupLink(request, 0);
            try self.updateMembership(iface, iface.stack.ports, address, selected.index, join);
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
                    const owner = try self.egress(peer, .{}, true);
                    return if (owner.stack6.config.owns(peer.ip)) 1500 else owner.stack6.config.info.mtu;
                },
                posix.IPV6_MULTICAST_IF => {
                    if (value) |v| {
                        if (v < 0 or (v != 0 and !net.present(@intCast(v)))) return error.NoDevice;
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
            const fixed = try routes.combine(self.settings().device, request.ipv6mr_interface);
            const index: u32 = if (fixed != 0) fixed else if (scope == 1 or iface.device == null) native.loopback_index else iface.index;
            if (!net.present(index) or (scope == 1 and index != native.loopback_index)) return error.NoDevice;
            try self.updateMembership(iface, iface.stack6.ports, address, @intCast(index), join);
        }

        fn attach(self: *Datagram, iface: *Interface, address: udp.Address) !*udp.Endpoint {
            const stack = &iface.stack;
            const ep = if (v6)
                try iface.stack6.ports.bindSocket(iface.allocator, self.endpoint, self.unbound, address, iface.stack6.config.view(), 0)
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

        /// Bind once. Wildcard ports span every interface unless pinned.
        pub fn bind(self: *Datagram, address: udp.Address) !void {
            const network = try lockInterface();
            defer network.lock.unlock();
            const fixed = self.settings().device;
            if (v6) {
                const fallback = if (fixed != 0) fixed else if (address.ip.isMulticast())
                    (if (network.device != null and address.ip.bytes[1] & 15 != 1) network.index else native.loopback_index)
                else
                    0;
                const normalized = try address.normalize(fallback);
                const iface = try net.selectLocked(try routes.combine(fixed, normalized.scope), .{ .v6 = normalized.ip }, .{ .v6 = normalized.ip });
                _ = try self.attach(iface, normalized);
            } else {
                const iface = try net.selectLocked(fixed, .{ .v4 = address.ip }, .{ .v4 = address.ip });
                _ = try self.attach(iface, address);
            }
        }

        /// A successful connect pins the route with the peer. Disconnect
        /// restores automatic selection without giving up the local port.
        pub fn connect(self: *Datagram, target: ?udp.Address) !void {
            const network = try lockInterface();
            defer network.lock.unlock();
            defer if (self.endpoint) |ep| io_wait.notify(ep);
            var peer = target orelse {
                if (self.endpoint) |ep| try ep.setPeer(null);
                return;
            };
            const iface = try self.egress(peer, .{}, false);
            const source = self.local();
            var index = connectedLink(iface, peer);
            if (v6) {
                const opts = self.settings().*;
                const fallback = try udp6.selectIndex(peer, .{}, opts, if (iface.device != null) iface.index else 0);
                peer = try peer.normalize(if (fallback != 0) fallback else source.scope);
                const route = try iface.stack6.datagramPath(source, peer, opts, .{});
                if (peer.ip.isMulticast()) index = route.index;
            } else {
                if (peer.port == 0) return error.InvalidAddress;
                const stack = &iface.stack;
                if (try groups.route(iface.index, stack.address, stack.mask, self.settings().*, source.ip, peer.ip, .{}, 64)) |route| {
                    index = @intCast(route.source.index);
                } else {
                    if (stack.address == 0 and !stack.isLocal(peer.ip)) return error.WouldBlock;
                    try stack.validatePeer(peer);
                    _ = try ip_address.source(source.ip, peer.ip, stack.address);
                }
            }
            const ep = try self.bound(iface);
            try ep.connectOn(peer, index);
        }

        /// Read the shared default peer under the network mutex.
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
            if (self.endpoint) |ep| {
                const peer = ep.peer orelse return ep.local;
                const owner = try self.egress(peer, .{}, true);
                return ep.localAddress(if (v6) owner.stack6.config.view() else owner.stack.address);
            }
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
            const owner = if (ep.peer) |peer| self.egress(peer, .{}, true) catch return ready | posix.POLLERR else iface;
            const routed = v6 or owner.stack.address != 0 or (if (ep.peer) |peer| owner.stack.isLocal(peer.ip) or groups.multicast(peer.ip) else true);
            if (routed and ep.writable(time.uptimeUs())) ready |= posix.POLLOUT;
            return ready;
        }

        /// A nonblocking ARP miss only sends a probe and leaves the payload with the caller.
        pub fn send(self: *Datagram, override: ?udp.Address, bytes: []const u8, options: udp.Transmit, dont_wait: bool) !void {
            const network = try lockInterface();
            defer network.lock.unlock();
            if (self.endpoint == null and override == null) return error.DestinationRequired;
            const ep = try self.bound(network);
            if (ep.takeRefusal()) return error.ConnectionRefused;
            const peer = try ep.destination(override);
            const iface = try self.egress(peer, options, override == null);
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
