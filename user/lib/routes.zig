//! Userspace route queries over Linux NETLINK_ROUTE. Each query owns
//! its socket and sequence space. Only decoded values escape the caller's
//! bounded receive buffer, including when a dump spans several datagrams.

const std = @import("std");
const abi = @import("cater_abi");
const nl = abi.netlink;
const p = abi.posix;
const api = @import("posix.zig");
const mem = std.mem;

/// Two IPv4 and one IPv6 loopback entries plus three IPv4 and five IPv6
/// entries for every possible Ethernet adapter.
pub const capacity = 3 + 8 * abi.net_link.capacity;

/// A route address without a port. IPv4 is stored in host order.
pub const Address = union(enum) {
    v4: u32,
    v6: abi.ipv6.Address,

    /// Format a numeric literal without an interface suffix.
    pub fn format(self: Address, buf: *[39]u8) []const u8 {
        return switch (self) {
            .v4 => |ip| @import("ipv4.zig").format(ip, buf[0..15]),
            .v6 => |ip| @import("ipv6.zig").format(ip, buf),
        };
    }

    fn read(family: u8, data: []const u8) !Address {
        if (family == p.AF_INET and data.len == 4) return .{ .v4 = mem.readInt(u32, data[0..4], .big) };
        if (family == p.AF_INET6 and data.len == 16) return .{ .v6 = .{ .bytes = data[0..16].* } };
        return error.InvalidAddress;
    }
};

/// A connected, local or via-gateway route. The output index also
/// identifies the zone for any link-local IPv6 address in the record.
pub const Route = struct {
    destination: Address,
    bits: u8,
    index: u32 = 0,
    table: u32,
    metric: u32 = 0,
    kind: nl.Route.RouteKind,
    gateway: ?Address = null,
    source: ?Address = null,

    fn decode(message: nl.Record(nl.Header)) !Route {
        const r = try message.value(nl.Route);
        const v6 = r.family == p.AF_INET6;
        if (!v6 and r.family != p.AF_INET) return error.InvalidAddress;
        if (r.bits > @as(u8, if (v6) 128 else 32)) return error.InvalidAddress;
        var row: Route = .{
            .destination = if (v6) .{ .v6 = .any } else .{ .v4 = 0 },
            .bits = r.bits,
            .table = r.table,
            .kind = r.kind,
        };
        var has_destination = false;
        var it = try message.attributes(nl.Route);
        while (try it.next()) |attr| {
            const kind: nl.Route.Attr = @fromBackingInt(attr.header.kind);
            switch (kind) {
                .destination => {
                    row.destination = try Address.read(r.family, attr.bytes);
                    has_destination = true;
                },
                .gateway => row.gateway = try Address.read(r.family, attr.bytes),
                .preferred_source => row.source = try Address.read(r.family, attr.bytes),
                .table, .output, .metric => {
                    if (attr.bytes.len != 4) return error.InvalidArgument;
                    const value = try attr.value(u32);
                    switch (kind) {
                        .table => row.table = value,
                        .output => row.index = value,
                        .metric => row.metric = value,
                        else => unreachable,
                    }
                },
                else => {},
            }
        }
        if (row.index == 0 or (r.bits != 0 and !has_destination)) return error.IncompleteRoute;
        return row;
    }
};

const Request = struct {
    bytes: [56]u8 = undefined,
    len: usize = @sizeOf(nl.Header) + @sizeOf(nl.Route),

    fn attr(self: *Request, kind: nl.Route.Attr, data: []const u8) void {
        const h: nl.AttrHeader = .{ .kind = @backingInt(kind), .len = @intCast(data.len + 4) };
        @memcpy(self.bytes[self.len..][0..4], mem.asBytes(&h));
        @memcpy(self.bytes[self.len + 4 ..][0..data.len], data);
        self.len += h.len;
    }

    fn encode(family: u8, target: ?Address, index: u32) Request {
        var req: Request = .{};
        var body: nl.Route = .{ .family = family };
        if (target) |dest| {
            body.bits = if (dest == .v4) 32 else 128;
            switch (dest) {
                .v4 => |ip| req.attr(.destination, mem.asBytes(&mem.nativeToBig(u32, ip))),
                .v6 => |ip| req.attr(.destination, &ip.bytes),
            }
        }
        if (index != 0) req.attr(.output, mem.asBytes(&index));
        const h: nl.Header = .{
            .len = @intCast(req.len),
            .kind = .get_route,
            .flags = if (target == null) nl.Header.request | nl.Header.dump else nl.Header.request,
            .seq = 1,
        };
        @memcpy(req.bytes[0..16], mem.asBytes(&h));
        @memcpy(req.bytes[16..28], mem.asBytes(&body));
        return req;
    }
};

const Response = struct {
    port: u32,
    dump: bool,
    out: []Route,
    count: usize = 0,

    fn consume(self: *Response, bytes: []const u8) !bool {
        var messages: nl.Messages = .{ .rest = bytes };
        while (try messages.next()) |msg| {
            const h = msg.header;
            if (h.seq != 1 or h.port != self.port) return error.UnexpectedReply;
            if (h.kind == .failure) {
                const code = try msg.value(i32);
                if (code == p.negErrno(.ENODEV)) return error.NoDevice;
                if (code == p.negErrno(.ENETUNREACH)) return error.NetworkUnreachable;
                if (code == p.negErrno(.EADDRNOTAVAIL)) return error.AddressNotAvailable;
                return error.QueryRejected;
            }
            if ((h.flags & nl.Header.multi != 0) != self.dump) return error.UnexpectedReply;
            if (h.kind == .done) {
                if (!self.dump or messages.rest.len != 0 or try msg.value(i32) != 0) return error.IncompleteDump;
                return true;
            }
            if (h.kind != .new_route) return error.UnexpectedReply;
            if (self.count >= self.out.len) return error.BufferTooSmall;
            self.out[self.count] = try Route.decode(msg);
            self.count += 1;
        }
        if (bytes.len == 0) return error.UnexpectedReply;
        return !self.dump;
    }
};

fn query(family: u8, target: ?Address, index: u32, out: []Route) !usize {
    const rc = api.socket(p.AF_NETLINK, p.SOCK_RAW | p.SOCK_CLOEXEC, p.NETLINK_ROUTE);
    if (rc < 0) return error.SocketUnavailable;
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    const req = Request.encode(family, target, index);
    if (api.send(fd, req.bytes[0..req.len], 0) != req.len) return error.SendFailed;
    var address: nl.Address = .{};
    var size: u32 = @sizeOf(nl.Address);
    if (api.syscall3(p.Sys.getsockname, @intCast(fd), @intFromPtr(&address), @intFromPtr(&size)) != 0 or
        size != @sizeOf(nl.Address) or address.family != p.AF_NETLINK or address.port == 0) return error.NoPort;
    var response: Response = .{ .port = address.port, .dump = target == null, .out = out };
    // The kernel publishes the entire reply before send returns. An empty
    // queue before DONE is an incomplete dump, never a successful short list.
    var packet: [2048]u8 = undefined;
    while (true) {
        const n = api.recv(fd, &packet, p.MSG_DONTWAIT | p.MSG_TRUNC);
        if (n == p.negErrno(.EINTR)) continue;
        if (n <= 0 or n > packet.len) return error.IncompleteDump;
        if (try response.consume(packet[0..@intCast(n)])) return response.count;
    }
}

/// List one family or both (AF_UNSPEC). Index zero selects every device.
pub fn list(family: u16, index: u32, out: []Route) !usize {
    if (family != p.AF_UNSPEC and family != p.AF_INET and family != p.AF_INET6) return error.InvalidAddress;
    return query(@intCast(family), null, index, out);
}

/// Resolve an exact destination. Index zero delegates device selection.
pub fn lookup(destination: Address, index: u32) !Route {
    var out: [1]Route = undefined;
    const n = try query(if (destination == .v4) p.AF_INET else p.AF_INET6, destination, index, &out);
    if (n != 1) return error.IncompleteRoute;
    return out[0];
}

test "route lookup encodes IPv4 in network order and preserves the IPv6 zone" {
    const t = std.testing;
    const v4 = Request.encode(p.AF_INET, .{ .v4 = 0x0a2a012a }, 0);
    try t.expectEqualSlices(u8, &.{ 10, 42, 1, 42 }, v4.bytes[32..v4.len]);
    const v6 = Request.encode(p.AF_INET6, .{ .v6 = .loopback }, 3);
    try t.expectEqual(v6.bytes.len, v6.len);
    var messages: nl.Messages = .{ .rest = &v6.bytes };
    const msg = (try messages.next()).?;
    try t.expectEqual(128, (try msg.value(nl.Route)).bits);
    var attrs = try msg.attributes(nl.Route);
    try t.expect((try Address.read(p.AF_INET6, (try attrs.next()).?.bytes)).v6.eql(.loopback));
    try t.expectEqual(3, try (try attrs.next()).?.value(u32));
    try t.expect(try attrs.next() == null);
    try t.expectError(error.InvalidAddress, Address.read(p.AF_INET6, v4.bytes[32..36]));
}

test "route reader requires matching port, sequence, fields, capacity and dump completion" {
    const t = std.testing;
    var row = Request.encode(p.AF_INET, .{ .v4 = 0x7f000001 }, 2);
    var h: nl.Header = .{ .kind = .new_route, .len = @intCast(row.len), .flags = nl.Header.multi, .seq = 1 };
    var out: [1]Route = undefined;
    var response: Response = .{ .port = 12, .dump = true, .out = &out };
    for (0..2) |i| {
        h.port = if (i == 0) 0 else 12;
        h.seq = if (i == 0) 1 else 2;
        @memcpy(row.bytes[0..16], mem.asBytes(&h));
        try t.expectError(error.UnexpectedReply, response.consume(row.bytes[0..row.len]));
    }
    h.seq = 1;
    h.len -= 8;
    @memcpy(row.bytes[0..16], mem.asBytes(&h));
    try t.expectError(error.IncompleteRoute, response.consume(row.bytes[0..h.len]));
    h.len += 8;
    @memcpy(row.bytes[0..16], mem.asBytes(&h));
    try t.expect(!try response.consume(row.bytes[0..h.len]));
    try t.expectEqual(2, out[0].index);
    try t.expectEqual(0x7f000001, out[0].destination.v4);
    try t.expectError(error.BufferTooSmall, response.consume(row.bytes[0..h.len]));
    h.kind = .done;
    h.len = 20;
    @memcpy(row.bytes[0..16], mem.asBytes(&h));
    try t.expectError(error.IncompleteDump, response.consume(row.bytes[0..h.len]));
    @memset(row.bytes[16..20], 0);
    try t.expect(try response.consume(row.bytes[0..h.len]));
}
