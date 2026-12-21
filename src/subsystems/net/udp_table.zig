//! Layer 3 shared UDP queues, bind transactions and delivery selection.
//! The interface mutex serializes all operations except final release.
//! Family policies describe addresses and routing, never descriptor state.
const std = @import("std");
const links = @import("../../abi/net_link.zig");

/// Specialize once per address family while retaining typed addresses,
/// control records, subscriptions and protocol-specific payload limits.
pub fn Ports(comptime Family: type) type {
    return struct {
        const Address = Family.Address;
        const Metadata = Family.Metadata;
        const max_payload = Family.max_payload;

        /// One complete datagram. A zero length is distinct from an empty queue.
        pub const Packet = struct {
            source: Address,
            metadata: Metadata,
            len: usize,
            data: [max_payload]u8,
        };

        /// A file pins the endpoint, including its reserved head during usercopy.
        pub const Endpoint = struct {
            local: Address,
            generation: u64 = 0,
            settings: Family.Settings = .{},
            memberships: Family.Memberships = .{},
            dropped: std.atomic.Value(bool) = .init(false),
            reading: bool = false,
            copying: bool = false,
            peer: ?Address = null,
            read_closed: bool = false,
            write_closed: bool = false,
            drops: u16 = 0,
            overflows: u32 = 0,
            // Match a port-unreachable quote against the last transmitted UDP header.
            last_tx: ?struct { link: u32, source: Family.Ip, header: [8]u8 } = null,
            refused: bool = false,
            reporting: bool = false,
            // A nonblocking send on a cold route retains no caller payload.
            resolving: ?Family.Ip = null,
            resolving_link: u32 = 0,
            connected_link: u32 = 0,
            retry_us: u64 = 0,

            packets: [4]Packet = undefined,
            first: usize = 0,
            count: usize = 0,

            fn accepts(self: *const Endpoint, link: u32) bool {
                const fixed = self.settings.device;
                return (fixed == 0 or fixed == link) and (self.connected_link == 0 or self.connected_link == link) and Family.groupScope(self.local, @intCast(link));
            }

            /// Preserve the explicit binding and discard packets from a previous
            /// association. Never recycle a head pinned by an unlocked user copy.
            pub fn setPeer(self: *Endpoint, peer: ?Address) !void {
                return self.connectOn(peer, 0);
            }

            /// A connected wildcard must not receive the same tuple from
            /// another network, even when both networks use the same prefix.
            pub fn connectOn(self: *Endpoint, peer: ?Address, link: u32) !void {
                if (self.copying or self.reporting) return error.Busy;
                if (self.peer) |old| {
                    if (peer != null and old.eql(peer.?) and self.connected_link == link) return;
                } else if (peer == null) return;
                self.drops +|= @intCast(self.count);
                self.count = 0;
                self.first = 0;
                self.peer = peer;
                self.connected_link = if (peer != null) link else 0;
                self.resolving = null;
                self.last_tx = null;
                self.refused = false;
                self.read_closed = false;
                self.write_closed = false;
            }

            /// Resolve a connected wildcard binding against the current local routes.
            pub fn localAddress(self: *const Endpoint, interface: Family.Interface) Address {
                return Family.localAddress(self.local, self.peer, self.settings, interface);
            }

            /// A destination override applies to one datagram only.
            pub fn destination(self: *const Endpoint, override: ?Address) !Address {
                if (self.write_closed) return error.PeerClosed;
                return override orelse self.peer orelse error.DestinationRequired;
            }

            /// One queued error is consumed by SO_ERROR or the next transfer.
            pub fn takeRefusal(self: *Endpoint) bool {
                if (!self.refused) return false;
                self.refused = false;
                return true;
            }

            /// A lost reply permits another attempt after the resolution deadline.
            pub fn writable(self: *const Endpoint, now: u64) bool {
                return !self.write_closed and (self.resolving == null or now >= self.retry_us);
            }

            /// Append if the queue has space and this peer is eligible.
            pub fn push(self: *Endpoint, source: Address, metadata: Metadata, bytes: []const u8) void {
                // Drop a new arrival on overflow. The oldest packet may be in use
                // by a reader copying to userspace without the interface mutex.
                if (self.read_closed or (self.peer != null and !self.peer.?.eql(source)) or
                    bytes.len > max_payload)
                {
                    self.drops +|= 1;
                    return;
                }
                if (self.count == self.packets.len) {
                    self.drops +|= 1;
                    self.overflows +%= 1;
                    return;
                }
                const packet = &self.packets[(self.first + self.count) % self.packets.len];
                packet.source = source;
                packet.metadata = metadata;
                packet.metadata.port = self.local.port;
                packet.metadata.overflows = self.overflows;
                packet.len = bytes.len;
                @memcpy(packet.data[0..bytes.len], bytes);
                self.count += 1;
            }

            /// Borrows the oldest packet until the single reader calls pop.
            pub fn peek(self: *const Endpoint) ?*const Packet {
                return if (self.count == 0) null else &self.packets[self.first];
            }

            /// Total payload bytes across the occupied ring positions.
            pub fn queuedBytes(self: *const Endpoint) u16 {
                var total: u16 = 0;
                for (0..self.count) |i| total += @intCast(self.packets[(self.first + i) % self.packets.len].len);
                return total;
            }

            /// Consumes one packet including any tail truncated by the caller.
            pub fn pop(self: *Endpoint) void {
                std.debug.assert(self.count != 0);
                self.first = (self.first + 1) % self.packets.len;
                self.count -= 1;
            }

            /// Hands storage back to the table. The caller must not touch it again.
            pub fn release(self: *Endpoint) void {
                self.dropped.store(true, .release);
            }
        };

        /// UDP bindings, receive queues and per-interface subscriptions.
        pub const Table = struct {
            slots: [Family.capacity]?*Endpoint = @splat(null),
            cursor: u16 = 49152,
            queries: [links.capacity]u16 = @splat(0),
            generation: u64 = 0,
            notify: ?*const fn (*const anyopaque) void = null,

            fn find(self: *const Table, address: Address) ?*Endpoint {
                for (self.slots) |slot| {
                    const ep = slot orelse continue;
                    if (ep.local.port == address.port and Family.overlaps(ep.local.ip, address.ip)) return ep;
                }
                return null;
            }

            fn inUse(self: *const Table, port: u16, reserved: u16) bool {
                return port == reserved or std.mem.indexOfScalar(u16, &self.queries, port) != null;
            }

            /// Reserve a native query port until the owning adapter finishes.
            pub fn reserveQuery(self: *Table, link: u32) u16 {
                const slot = links.slotForIndex(link).?;
                std.debug.assert(self.queries[slot] == 0);
                const port = self.ephemeral(0);
                self.queries[slot] = port;
                return port;
            }

            /// Other adapters may still have outstanding native exchanges.
            pub fn releaseQuery(self: *Table, link: u32) void {
                self.queries[links.slotForIndex(link).?] = 0;
            }

            /// Allocates an ephemeral source port for sockets and native queries.
            pub fn ephemeral(self: *Table, reserved: u16) u16 {
                // The bounded port table is much smaller than the ephemeral range.
                while (true) {
                    const port = self.cursor;
                    self.cursor = if (port == 65535) 49152 else port + 1;
                    if (!self.inUse(port, reserved) and self.find(.{ .ip = Family.any, .port = port }) == null) return port;
                }
            }

            /// Allocate storage for membership changes without choosing a source port.
            pub fn reserve(self: *Table, allocator: std.mem.Allocator, settings: Family.Settings) !*Endpoint {
                self.reap(allocator);
                for (&self.slots) |*slot| {
                    if (slot.* != null) continue;
                    const ep = try allocator.create(Endpoint);
                    ep.* = .{ .local = .{ .ip = Family.any, .port = 0 }, .settings = settings };
                    slot.* = ep;
                    return ep;
                }
                return error.NoBufferSpace;
            }

            /// Resolve a local address and inspect all overlapping binds before
            /// publishing the port. A failed bind preserves any earlier joins.
            pub fn place(self: *Table, ep: *Endpoint, requested: Address, context: Family.Bind, reserved: u16) !void {
                if (ep.local.port != 0) return error.InvalidArgument;
                try Family.validate(requested, context);
                const port = if (requested.port == 0) self.ephemeral(reserved) else requested.port;
                if (Family.reserved(port) or self.inUse(port, reserved)) return error.AddressInUse;
                for (self.slots) |entry| {
                    const other = entry orelse continue;
                    if (other.local.port != port or other.dropped.load(.acquire) or !Family.overlaps(other.local.ip, requested.ip)) continue;
                    if (ep.settings.device != 0 and other.settings.device != 0 and ep.settings.device != other.settings.device) continue;
                    if (!ep.settings.reuse or !other.settings.reuse) return error.AddressInUse;
                }
                self.generation +%= 1;
                ep.generation = self.generation;
                ep.local = requested;
                ep.local.port = port;
            }

            /// Bind a fresh socket or rebind an unnumbered membership holder.
            pub fn bindSocket(self: *Table, allocator: std.mem.Allocator, previous: ?*Endpoint, settings: Family.Settings, requested: Address, context: Family.Bind, reserved: u16) !*Endpoint {
                const ep = previous orelse try self.reserve(allocator, settings);
                errdefer if (previous == null) {
                    ep.release();
                    self.reap(allocator);
                };
                try self.place(ep, requested, context, reserved);
                return ep;
            }

            /// Bind a new ordinary endpoint without any preconfigured options.
            pub fn bind(self: *Table, allocator: std.mem.Allocator, requested: Address, interface: Family.Interface, reserved: u16) !*Endpoint {
                return self.bindSocket(allocator, null, .{}, requested, Family.bindContext(interface), reserved);
            }

            /// Reports whether the timer can stop reaping after a device failure.
            pub fn empty(self: *const Table) bool {
                for (self.slots) |slot| if (slot != null) return false;
                return true;
            }

            /// Releases dropped endpoints under the interface mutex.
            pub fn reap(self: *Table, allocator: std.mem.Allocator) void {
                for (&self.slots) |*slot| {
                    const ep = slot.* orelse continue;
                    if (ep.dropped.load(.acquire)) {
                        slot.* = null;
                        allocator.destroy(ep);
                    }
                }
            }

            /// Record the actual sender even when several reusable binds share
            /// a tuple. An identical ICMP quote can describe only the latest send.
            pub fn noteSend(self: *const Table, link: u32, generation: u64, dest: Address, local: Address, header: [8]u8) void {
                for (self.slots) |entry| {
                    const ep = entry orelse continue;
                    if (ep.local.port != local.port or ep.dropped.load(.acquire)) continue;
                    const peer = ep.peer orelse continue;
                    if (!peer.eql(dest)) continue;
                    if (ep.generation == generation) {
                        ep.last_tx = .{ .link = link, .source = local.ip, .header = header };
                    } else if (ep.last_tx) |other| {
                        if (other.link == link and Family.equal(other.source, local.ip) and std.mem.eql(u8, &other.header, &header)) ep.last_tx = null;
                    }
                }
            }

            /// A stale quote after a peer change or a duplicate ICMP error is ignored.
            pub fn refuse(self: *const Table, link: u32, dest: Address, local: Address, header: [8]u8) void {
                for (self.slots) |entry| {
                    const ep = entry orelse continue;
                    if (ep.local.port != local.port or ep.dropped.load(.acquire)) continue;
                    const peer = ep.peer orelse continue;
                    const sent = ep.last_tx orelse continue;
                    if (sent.link != link or !peer.eql(dest) or !Family.equal(sent.source, local.ip) or !std.mem.eql(u8, &sent.header, &header)) continue;
                    ep.last_tx = null;
                    ep.refused = true;
                    if (self.notify) |wake| wake(ep);
                    return;
                }
            }

            // Unicast goes to one socket. Prefer the connected peer and the exact
            // local address, breaking ties by bind order rather than by slot reuse.
            fn select(self: *const Table, link: u32, interface: Family.Interface, dest: Address, source: Address) ?*Endpoint {
                var chosen: ?*Endpoint = null;
                var best: u8 = 0;
                for (self.slots) |entry| {
                    const ep = entry orelse continue;
                    if (!ep.accepts(link) or ep.local.port != dest.port or !Family.overlaps(ep.local.ip, dest.ip) or ep.dropped.load(.acquire)) continue;
                    if (ep.peer) |peer| {
                        if (!peer.eql(source) or !Family.equal(ep.localAddress(interface).ip, dest.ip)) continue;
                    }
                    const score: u8 = @as(u8, @intFromBool(ep.peer != null)) * 4 + @as(u8, @intFromBool(!Family.equal(ep.local.ip, Family.any))) * 2 + @as(u8, @intFromBool(ep.settings.device != 0));
                    if (chosen == null or score > best or (score == best and ep.generation > chosen.?.generation)) {
                        chosen = ep;
                        best = score;
                    }
                }
                return chosen;
            }

            fn enqueue(self: *const Table, ep: *Endpoint, source: Address, metadata: Metadata, bytes: []const u8) bool {
                const count = ep.count;
                ep.push(source, metadata, bytes);
                if (ep.count == count) return false;
                if (self.notify) |wake| wake(ep);
                return true;
            }

            /// Return false for a closed port or unmatched peer. A queue at capacity
            /// still belongs to a live socket and must not generate a refusal.
            pub fn deliver(self: *const Table, interface: Family.Interface, port: u16, source: Address, metadata: Metadata, bytes: []const u8) bool {
                return self.deliverResult(interface, port, source, metadata, bytes) != .closed;
            }

            /// Preserve queue pressure separately from a missing binding.
            pub fn deliverResult(self: *const Table, interface: Family.Interface, port: u16, source: Address, metadata: Metadata, bytes: []const u8) enum { closed, queued, dropped } {
                const link: u32 = if (metadata.link != 0) metadata.link else @intCast(metadata.ifindex);
                const ep = self.select(link, interface, .{ .ip = metadata.destination, .port = port }, source) orelse {
                    for (self.slots) |entry| {
                        const rejected = entry orelse continue;
                        if (rejected.accepts(link) and rejected.local.port == port and rejected.peer != null and !rejected.dropped.load(.acquire) and
                            Family.equal(rejected.localAddress(interface).ip, metadata.destination)) rejected.drops +|= 1;
                    }
                    return .closed;
                };
                return if (self.enqueue(ep, source, metadata, bytes)) .queued else .dropped;
            }

            /// Interface membership includes groups implicitly joined by all hosts.
            pub fn joined(self: *const Table, address: Family.Ip, index: i32) bool {
                if (Family.implicit(address)) return true;
                for (self.slots) |entry| {
                    const ep = entry orelse continue;
                    if (!ep.dropped.load(.acquire) and ep.memberships.find(address, index) != null) return true;
                }
                return false;
            }

            /// Each subscriber owns an independent ring and overflow counter.
            /// A full queue cannot prevent delivery to any other matching port.
            pub fn fanout(self: *const Table, port: u16, source: Address, metadata: Metadata, bytes: []const u8, stats: *Family.Statistics) void {
                const group = Family.multicast(metadata.destination);
                if (group and !self.joined(metadata.destination, metadata.ifindex)) return;
                for (self.slots) |entry| {
                    const ep = entry orelse continue;
                    if (ep.local.port != port or ep.dropped.load(.acquire) or !Family.overlaps(ep.local.ip, metadata.destination)) continue;
                    if (!ep.accepts(@intCast(metadata.ifindex))) continue;
                    if (group and !ep.settings.all and ep.memberships.find(metadata.destination, metadata.ifindex) == null) continue;
                    if (ep.peer) |peer| {
                        if (!peer.eql(source)) continue;
                    }
                    if (self.enqueue(ep, source, metadata, bytes)) {
                        stats.delivered +%= 1;
                    } else stats.dropped +%= 1;
                }
            }
        };
    };
}
