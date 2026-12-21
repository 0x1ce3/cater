//! Layer 3 response construction for Linux routing sockets. Encoding uses
//! only private storage. A producer publishes complete datagrams together,
//! so an allocation or size error cannot expose a partial dump.

const std = @import("std");
const mem = std.mem;
const nl = @import("../../abi/netlink.zig");
const p = @import("../../abi/posix.zig");
const Address6 = @import("../../abi/ipv6.zig").Address;
const links = @import("../../abi/net_link.zig");
const status = @import("status.zig");
const Row = status.Row;

const Error = error{NoBufferSpace};

/// A complete response for one send. Every datagram contains whole
/// messages, including alignment bytes cleared before publication.
pub const Reply = struct {
    storage: [6144]u8 = undefined,
    ends: [32]u16 = undefined,
    count: usize = 0,
    next: usize = 0,
    used: usize = 0,
    start: usize = 0,
    port: u32,
    sequence: u32 = 0,
    multi: bool = false,

    /// Return the immutable head while the reader owns its reservation.
    pub fn current(self: *const Reply) []const u8 {
        const offset = if (self.next == 0) 0 else self.ends[self.next - 1];
        return self.storage[offset..self.ends[self.next]];
    }

    fn boundary(self: *Reply) Error!void {
        if (self.count == self.ends.len) return error.NoBufferSpace;
        self.ends[self.count] = @intCast(self.used);
        self.count += 1;
    }

    fn append(self: *Reply, data: []const u8) Error!void {
        if (data.len > self.storage.len - self.used) return error.NoBufferSpace;
        @memcpy(self.storage[self.used..][0..data.len], data);
        self.used += data.len;
    }

    fn pad(self: *Reply) Error!void {
        const zeros = [_]u8{ 0, 0, 0 };
        const padding = mem.alignForward(usize, self.used, 4) - self.used;
        try self.append(zeros[0..padding]);
    }

    fn begin(self: *Reply, kind: nl.Kind, body: anytype) Error!void {
        self.start = self.used;
        const header: nl.Header = .{
            .kind = kind,
            .seq = self.sequence,
            .port = self.port,
            .flags = if (self.multi) nl.Header.multi else 0,
        };
        try self.append(mem.asBytes(&header));
        try self.append(mem.asBytes(&body));
    }

    fn finish(self: *Reply) Error!void {
        const length: u32 = @intCast(self.used - self.start);
        @memcpy(self.storage[self.start..][0..4], mem.asBytes(&length));
        try self.pad();
        // Keep each receive below 2 KiB even on a full neighbor table.
        const previous: usize = if (self.count == 0) 0 else self.ends[self.count - 1];
        if (self.used - previous >= 1280) try self.boundary();
    }

    /// End a transaction, including a separate status datagram for dumps.
    pub fn complete(self: *Reply) Error!void {
        if (self.count == 0 or self.used != self.ends[self.count - 1]) {
            if (self.used != 0) try self.boundary();
        }
        if (self.multi) {
            try self.begin(.done, @as(i32, 0));
            try self.finish();
            try self.boundary();
        }
    }

    /// Return a Linux nlmsgerr. Failed requests include the original body.
    pub fn failure(self: *Reply, request: nl.Record(nl.Header), code: ?p.Errno) Error!void {
        self.multi = false;
        const value: i32 = if (code) |e| @intCast(p.negErrno(e)) else 0;
        try self.begin(.failure, value);
        try self.append(mem.asBytes(&request.header));
        if (code != null) try self.append(request.bytes);
        try self.finish();
    }

    fn attr(self: *Reply, comptime A: type, kind: A, data: []const u8) Error!void {
        const h: nl.AttrHeader = .{ .len = @intCast(4 + data.len), .kind = @backingInt(kind) };
        try self.append(mem.asBytes(&h));
        try self.append(data);
        try self.pad();
    }

    fn number(self: *Reply, comptime A: type, kind: A, value: u32) Error!void {
        try self.attr(A, kind, mem.asBytes(&value));
    }

    fn label(self: *Reply, comptime A: type, kind: A, row: *const Row) Error!void {
        const req = links.Request.init(row.info.index).?;
        try self.attr(A, kind, req.ifname[0 .. row.name().len + 1]);
    }

    /// Report driver counters in both legacy 32-bit and 64-bit forms.
    pub fn link(self: *Reply, row: *const Row) Error!void {
        const A = nl.Link.Attr;
        const info = &row.info;
        const ip = &info.config.info;
        const loop = info.index == links.loopback;
        const up = info.flags & 1 != 0;
        try self.begin(.new_link, nl.Link{
            .hardware = if (loop) 772 else 1,
            .index = @intCast(info.index),
            .flags = info.flags | (if (up) @as(u32, 0x10000) else 0),
        });
        try self.label(A, .name, row);
        try self.number(A, .mtu, info.mtu);
        try self.number(A, .queue_length, 0);
        try self.attr(A, .mac, &ip.mac);
        try self.attr(A, .broadcast, if (loop) &@as([6]u8, @splat(0)) else &@as([6]u8, @splat(255)));
        try self.attr(A, .state, &.{if (up) 6 else 2});
        try self.attr(A, .carrier, &.{@intFromBool(up)});
        var wide: [25]u64 = @splat(0);
        wide[0..4].* = .{ ip.rx_frames, ip.tx_frames, row.rx_bytes, row.tx_bytes };
        wide[8] = row.multicast;
        var narrow: [24]u32 = undefined;
        for (&narrow, wide[0..narrow.len]) |*v, count| v.* = @truncate(count);
        try self.attr(A, .stats, mem.sliceAsBytes(&narrow));
        try self.attr(A, .stats64, mem.sliceAsBytes(&wide));
        try self.finish();
    }

    fn lifetime(self: *Reply, preferred: u32, valid: u32) Error!void {
        const info = [_]u32{ preferred, valid, 0, 0 };
        try self.attr(nl.InterfaceAddress.Attr, .cache_info, mem.sliceAsBytes(&info));
    }

    /// Send local and broadcast IPv4 addresses in network byte order.
    pub fn address4(self: *Reply, row: *const Row) Error!void {
        const A = nl.InterfaceAddress.Attr;
        const ip = &row.info.config.info;
        const loop = row.info.index == links.loopback;
        const flags: u8 = if (loop) 0x80 else 0;
        try self.begin(.new_address, nl.InterfaceAddress{
            .family = p.AF_INET,
            .bits = ip.prefix_len,
            .flags = flags,
            .scope = if (loop) 254 else 0,
            .index = row.info.index,
        });
        try self.number(A, .address, mem.nativeToBig(u32, ip.address));
        try self.number(A, .local, mem.nativeToBig(u32, ip.address));
        if (!loop and ip.prefix_len < 31) {
            const prefix: status.Route4 = .{ .bits = ip.prefix_len };
            try self.number(A, .broadcast, mem.nativeToBig(u32, ip.address | ~prefix.mask()));
        }
        try self.label(A, .label, row);
        try self.number(A, .flags, flags);
        const seconds = if (loop) std.math.maxInt(u32) else row.info.config.lease_seconds;
        try self.lifetime(seconds, seconds);
        try self.finish();
    }

    fn secondsLeft(deadline: u64, now: u64) u32 {
        return @intCast(@min(std.math.maxInt(u32), (deadline -| now) / 1_000_000));
    }

    /// Map the procfs scope to the distinct RT_SCOPE numbering.
    pub fn address6(self: *Reply, row: *const Row, item: status.Address6, now: u64) Error!void {
        const A = nl.InterfaceAddress.Attr;
        try self.begin(.new_address, nl.InterfaceAddress{
            .family = p.AF_INET6,
            .bits = item.prefix,
            .flags = item.flags,
            .scope = switch (item.scope) {
                0x10 => 254,
                0x20 => 253,
                else => 0,
            },
            .index = row.info.index,
        });
        try self.attr(A, .address, &item.ip.bytes);
        try self.number(A, .flags, item.flags);
        if (item.scope == 0) {
            const ip = &row.info.ipv6;
            try self.lifetime(secondsLeft(ip.preferred_until, now), secondsLeft(ip.valid_until, now));
        } else try self.lifetime(std.math.maxInt(u32), std.math.maxInt(u32));
        try self.finish();
    }

    fn route(self: *Reply, row: *const Row, family: u8, bits: u8, dest: []const u8, gateway: ?[]const u8, source: []const u8, kind: nl.Route.RouteKind) Error!void {
        const local = kind == .local;
        const A = nl.Route.Attr;
        const table: u8 = if (local) 255 else 254;
        try self.begin(.new_route, nl.Route{
            .family = family,
            .bits = bits,
            .table = table,
            .protocol = if (gateway == null) 2 else if (family == p.AF_INET6) 9 else 16,
            .scope = if (local) 254 else if (gateway == null and family == p.AF_INET) 253 else 0,
            .kind = kind,
        });
        if (bits != 0) try self.attr(A, .destination, dest);
        if (gateway) |next| try self.attr(A, .gateway, next);
        try self.number(A, .table, table);
        try self.number(A, .output, row.info.index);
        if (row.metric() != 0) try self.number(A, .metric, row.metric());
        if (source.len != 0) try self.attr(A, .preferred_source, source);
        try self.finish();
    }

    /// Encode an IPv4 connected, local or default route.
    pub fn route4(self: *Reply, row: *const Row, item: status.Route4, src: u32, kind: nl.Route.RouteKind) Error!void {
        const dest = mem.nativeToBig(u32, item.destination);
        const gateway = mem.nativeToBig(u32, item.gateway);
        const source = mem.nativeToBig(u32, src);
        try self.route(row, p.AF_INET, item.bits, mem.asBytes(&dest), if (gateway == 0) null else mem.asBytes(&gateway), mem.asBytes(&source), kind);
    }

    /// Encode IPv6 routes with an optional router and scoped output.
    pub fn route6(self: *Reply, row: *const Row, item: status.Route6, src: Address6, kind: nl.Route.RouteKind) Error!void {
        try self.route(row, p.AF_INET6, item.bits, &item.destination.bytes, if (item.gateway.isAny()) null else &item.gateway.bytes, if (src.isAny()) "" else &src.bytes, kind);
    }

    /// Emit a reachable ARP entry or one NUD record. An incomplete
    /// resolution has a destination but no usable link-layer address.
    pub fn neighbor(self: *Reply, row: *const Row, dst: []const u8, mac: ?[6]u8, state: u16, router: bool) Error!void {
        try self.begin(.new_neighbor, nl.Neighbor{
            .family = if (dst.len == 4) p.AF_INET else p.AF_INET6,
            .index = @intCast(row.info.index),
            .state = state,
            .kind = 1,
            .flags = if (router) 0x80 else 0,
        });
        try self.attr(nl.Neighbor.Attr, .destination, dst);
        if (mac) |value| try self.attr(nl.Neighbor.Attr, .mac, &value);
        try self.finish();
    }
};
