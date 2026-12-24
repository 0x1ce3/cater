//! Layer 3 TCP tuple and listener ownership. Each IP family has a
//! separate table under the same interface mutex. The TCP state machine
//! sees only ports, sequence numbers and segment limits. The caller owns
//! IP routing, link resolution, checksums and the lifetime of flow storage.
const std = @import("std");
const mem = std.mem;
const native = @import("cater_abi").native;
const device = @import("../../drivers/net/device.zig");
const Address6 = @import("cater_abi").ipv6.Address;
const tcp = @import("mod.zig");
const tcp_capacity = native.tcp_capacity;

/// An internal stream address. The tag keeps unrelated port spaces apart.
pub const Ip = union(enum) {
    v4: u32,
    v6: Address6,

    /// An exact match includes the address family.
    pub fn eql(self: Ip, other: Ip) bool {
        return switch (self) {
            .v4 => |a| other == .v4 and a == other.v4,
            .v6 => |a| other == .v6 and a.eql(other.v6),
        };
    }

    /// Wildcard for a new unbound socket in the same family.
    pub fn any(self: Ip) Ip {
        return if (self == .v4) .{ .v4 = 0 } else .{ .v6 = .any };
    }

    fn overlaps(self: Ip, other: Ip) bool {
        return switch (self) {
            .v4 => |a| other == .v4 and (a == 0 or other.v4 == 0 or a == other.v4),
            .v6 => |a| other == .v6 and (a.isAny() or other.v6.isAny() or a.eql(other.v6)),
        };
    }
};

/// Ports stay in host order until the TCP header is serialized.
pub const Address = struct {
    ip: Ip,
    port: u16,
    device: u32 = 0,
};

/// Address and routing state remain pinned while a stream is published.
pub const Flow = struct {
    client: tcp.Client,
    link: u32 = native.ethernet_index,
    source: Ip = .{ .v4 = 0 },
    target: Ip,
    hop: Ip = .{ .v4 = 0 },
    mac: ?device.Mac = null,
    listener: ?*Listener = null,
    dropped: std.atomic.Value(bool) = .init(false),

    /// The last handle can vanish before the timer reclaims the slot.
    /// Keep an orphan visible while the transport still owes a close.
    pub fn visible(self: *const Flow) bool {
        if (self.listener) |server| return !server.dropped.load(.acquire);
        if (!self.dropped.load(.acquire)) return true;
        return self.client.connected and self.client.failed == null and !self.client.complete();
    }

    /// The loopback listener owns a distinct selector inside the primary stack.
    pub fn selector(self: *const Flow) u32 {
        return if (@import("../route.zig").loopback(self.source)) native.loopback_index else self.link;
    }

    /// Reserve room for the appropriate IP header before TCP writes.
    pub fn segment(self: *const Flow, out: *device.Frame) []u8 {
        return if (self.target == .v6) out[@import("../ipv6/wire.zig").start..] else out[34..];
    }

    /// An active handshake starts only after the next hop is known.
    pub fn start(self: *Flow, now: u64, out: *device.Frame) usize {
        const iss = @as(u32, @truncate(now)) +% (@as(u32, self.client.local) << 16);
        return self.client.open(iss, now, self.segment(out));
    }

    /// Human-readable TCP state, including unresolved and half-closed flows.
    pub fn state(self: *const Flow) native.EndpointState {
        const c = &self.client;
        if (c.failed != null) return .failed;
        if (c.passive and !c.connected) return .syn_received;
        if (!c.connected) return if (c.outstanding()) .syn_sent else .resolving;
        if (c.complete()) return .closed;
        if (c.sent_fin and c.peer_fin) return .closing;
        if (c.sent_fin) return if (c.outstanding()) .fin_wait_1 else .fin_wait_2;
        return if (c.peer_fin) .close_wait else .established;
    }

    /// Sent payload bytes awaiting acknowledgment, excluding SYN and FIN.
    pub fn unacked(self: *const Flow) u16 {
        const c = &self.client;
        return if (c.connected and !c.sent_fin) @intCast(c.snd -% c.una) else 0;
    }
};

/// A bound port outlives its file until the interface reaps all pending
/// children. Accepted flows immediately become independent of the listener.
pub const Listener = struct {
    local: Address,
    dropped: std.atomic.Value(bool) = .init(false),
    backlog: usize = 0,
    pending: usize = 0,
    ready: [tcp_capacity]*Flow = undefined,
    count: usize = 0,

    /// Existing children keep their reservations when the backlog shrinks.
    pub fn listen(self: *Listener, limit: usize) void {
        self.backlog = std.math.clamp(limit, 1, tcp_capacity);
    }

    fn enqueue(self: *Listener, flow: *Flow) void {
        std.debug.assert(self.count < self.pending);
        self.ready[self.count] = flow;
        self.count += 1;
    }

    /// Unlinks a failed handshake, abandoned child or accepted connection.
    pub fn unlink(self: *Listener, flow: *Flow) void {
        std.debug.assert(flow.listener == self);
        if (flow.client.connected) {
            const i = mem.indexOfScalar(*Flow, self.ready[0..self.count], flow) orelse unreachable;
            self.count -= 1;
            mem.copyForwards(*Flow, self.ready[i..self.count], self.ready[i + 1 .. self.count + 1]);
        }
        self.pending -= 1;
        flow.listener = null;
    }

    /// Last file release can occur in a non-sleepable context.
    pub fn release(self: *Listener) void {
        self.dropped.store(true, .release);
    }
};

const Closed = struct {
    link: u32,
    source: Ip,
    target: Ip,
    last: tcp.TimeWait,
};

/// One bounded TCP namespace per address family. Passive opens allocate
/// through the interface callback after validating the SYN and backlog.
pub const Table = struct {
    flows: [tcp_capacity]?*Flow = @splat(null),
    bindings: [native.listener_capacity]?*Listener = @splat(null),
    allocate: ?*const fn (*Table, u32, Ip, tcp.Opening) ?*Flow = null,
    notify: ?*const fn (*const anyopaque) void = null,
    next_port: u16 = 49152,
    recent: [2 * tcp_capacity]?Closed = @splat(null),
    recent_index: usize = 0,

    /// Wake only the listener or flow whose predicate changed.
    pub fn changed(self: *const Table, key: *const anyopaque) void {
        if (self.notify) |wake| wake(key);
    }

    /// A device or address change can affect every stream in this table.
    pub fn wakeAll(self: *const Table) void {
        for (self.flows) |slot| if (slot) |flow| self.changed(flow);
        for (self.bindings) |slot| if (slot) |server| self.changed(server);
    }

    /// Count live flows including pending opens and deferred closes.
    pub fn count(self: *const Table) usize {
        var used: usize = 0;
        for (self.flows) |slot| used += @intFromBool(slot != null);
        return used;
    }

    /// The interface worker can stop only after all reservations retire.
    pub fn empty(self: *const Table) bool {
        for (self.bindings) |slot| if (slot != null) return false;
        for (self.flows) |slot| if (slot != null) return false;
        return true;
    }

    fn binding(self: *const Table, address: Address) ?*Listener {
        for (self.bindings) |slot| {
            const listener = slot orelse continue;
            if (listener.local.port == address.port and listener.local.ip.overlaps(address.ip) and (address.device == 0 or listener.local.device == 0 or listener.local.device == address.device)) return listener;
        }
        return null;
    }

    /// Reserve a validated wildcard or assigned local address.
    pub fn bind(self: *Table, listener: *Listener, local: Address, now: u64) !void {
        if (local.port != 0) {
            if (self.binding(local) != null) return error.AddressInUse;
            for (self.flows) |entry| {
                const flow = entry orelse continue;
                // Accepted children may survive a server restart.
                if (!flow.client.passive and flow.client.local == local.port and local.ip.overlaps(flow.source) and (local.device == 0 or local.device == flow.selector())) return error.AddressInUse;
            }
        }
        for (&self.bindings) |*slot| {
            if (slot.* != null) continue;
            listener.* = .{ .local = local };
            if (local.port == 0) listener.local.port = self.freePort(now);
            slot.* = listener;
            return;
        }
        return error.NoBufferSpace;
    }

    fn freePort(self: *Table, now: u64) u16 {
        // The tables are much smaller than the ephemeral range.
        next: while (true) {
            const port = self.next_port;
            self.next_port = if (port == 65535) 49152 else port + 1;
            for (self.bindings) |entry| {
                const server = entry orelse continue;
                if (server.local.port == port) continue :next;
            }
            for (self.flows) |entry| {
                const flow = entry orelse continue;
                if (flow.client.local == port) continue :next;
            }
            for (self.recent) |entry| {
                const old = entry orelse continue;
                if (old.last.local == port and now < old.last.expires) continue :next;
            }
            return port;
        }
    }

    /// Reserve the complete tuple before the first transmission. A local
    /// connection must leave a second slot for the passive child.
    pub fn attach(self: *Table, flow: *Flow, local: bool, now: u64) error{ NoBufferSpace, InvalidAddress, AddressInUse }!void {
        const stream = &flow.client;
        if (stream.port == 0) return error.InvalidAddress;
        if (local and self.count() + 2 > tcp_capacity and
            self.binding(.{ .ip = flow.target, .port = stream.port, .device = flow.selector() }) != null) return error.NoBufferSpace;
        const same = flow.source.eql(flow.target);
        if (stream.local == 0) {
            stream.local = self.freePort(now);
            if (same and stream.local == stream.port) stream.local = self.freePort(now);
        } else {
            if (same and stream.local == stream.port) return error.AddressInUse;
            for (self.flows) |entry| {
                const other = entry orelse continue;
                if (flow.link == other.link and other.source.eql(flow.source) and other.client.local == stream.local) return error.AddressInUse;
            }
            for (self.recent) |entry| {
                const old = entry orelse continue;
                if (old.link == flow.link and old.source.eql(flow.source) and old.last.local == stream.local and old.target.eql(flow.target) and
                    old.last.port == stream.port and now < old.last.expires) return error.AddressInUse;
            }
        }
        for (&self.flows) |*slot| {
            if (slot.* != null) continue;
            slot.* = flow;
            return;
        }
        return error.NoBufferSpace;
    }

    /// Retain only the final ACK and tuple after a clean close.
    pub fn detach(self: *Table, flow: *Flow, now: u64) void {
        for (&self.flows) |*slot| {
            if (slot.* != flow) continue;
            if (flow.listener) |listener| listener.unlink(flow);
            if (flow.client.complete()) {
                self.recent[self.recent_index] = .{ .link = flow.link, .source = flow.source, .target = flow.target, .last = flow.client.timeWait(now) };
                self.recent_index = (self.recent_index + 1) % self.recent.len;
            }
            slot.* = null;
            return;
        }
        unreachable;
    }

    /// A validated unicast segment can update only its exact tuple. The
    /// caller wraps the reply in the ingress family's network header.
    pub noinline fn receive(self: *Table, link: u32, src: device.Mac, sender: Ip, dest: Ip, body: []const u8, now: u64, out: []u8, mss: u16) usize {
        if (body.len < 20) return 0;
        const remote = mem.readInt(u16, body[0..2], .big);
        const local = mem.readInt(u16, body[2..4], .big);
        for (self.flows) |entry| {
            const flow = entry orelse continue;
            const stream = &flow.client;
            if (flow.link != link or flow.mac == null or !flow.source.eql(dest) or !flow.target.eql(sender) or
                stream.local != local or stream.port != remote) continue;
            const connected = stream.connected;
            const previous = stream.progress();
            const size = stream.receive(body, now, out);
            if (!connected and stream.connected) {
                if (flow.listener) |server| {
                    server.enqueue(flow);
                    self.changed(server);
                }
            }
            if (!mem.eql(u32, &previous, &stream.progress())) self.changed(flow);
            return size;
        }
        for (&self.recent) |*entry| {
            if (entry.*) |*old| {
                if (old.link != link or !old.source.eql(dest) or !old.target.eql(sender)) continue;
                const size = old.last.reply(body, now, out);
                if (size != 0) return size;
            }
        }
        const request = tcp.Opening.parse(body) orelse return 0;
        const server = self.binding(.{ .ip = dest, .port = local, .device = if (@import("../route.zig").loopback(dest)) native.loopback_index else link }) orelse return request.refuse(out);
        if (server.backlog == 0 or server.dropped.load(.acquire)) return request.refuse(out);
        // An exhausted backlog silently drops the SYN for a later retry.
        if (server.pending >= server.backlog) return 0;
        const allocate = self.allocate orelse return 0;
        for (&self.flows) |*slot| {
            if (slot.* != null) continue;
            const flow = allocate(self, link, sender, request) orelse return 0;
            flow.link = link;
            flow.source = dest;
            flow.mac = src;
            flow.listener = server;
            flow.client.setMss(mss, if (sender == .v6) 1220 else 536);
            server.pending += 1;
            slot.* = flow;
            const iss = @as(u32, @truncate(now)) +% (@as(u32, local) << 16) +% remote;
            return flow.client.answer(request, iss, now, out);
        }
        return 0;
    }
};
