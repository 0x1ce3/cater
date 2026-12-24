//! Layer 3 read-only route netlink. Decode complete messages from private
//! input and answer from one captured network generation. No socket lock
//! or user pointer is retained by the decoder.

const std = @import("std");
const mem = std.mem;
const p = @import("cater_abi").posix;
const nl = @import("cater_abi").netlink;
const links = @import("cater_abi").net_link;
const policy = @import("../route.zig");
const Ip = @import("../tcp/table.zig").Ip;
const Config = @import("../ipv6/autoconf.zig").Config;
const Address6 = @import("cater_abi").ipv6.Address;
const status = @import("../status.zig");
const ip4 = @import("../ip_address.zig");
const groups = @import("../ip_group.zig");
const Reply = @import("link_messages.zig").Reply;
const Message = nl.Record(nl.Header);
const Row = status.Row;

/// Requests can include multiple messages and alignment padding.
pub const max_request = 1024;

const Query = struct {
    family: u8 = 0,
    index: u32 = 0,
    name: ?[]const u8 = null,
    table: u32 = 0,
    dst: ?[]const u8 = null,
    src: ?[]const u8 = null,

    fn body(req: Message, comptime T: type, dump: bool) !T {
        // Traditional iproute and musl issue dumps with a one-byte
        // rtgenmsg and up to three bytes of trailing padding.
        if (dump and req.bytes.len >= 1 and req.bytes.len <= 4) return .{ .family = req.bytes[0] };
        return req.value(T);
    }

    fn attributes(req: Message, comptime T: type) !nl.Attributes {
        if (req.bytes.len <= 4) return .{ .rest = "" };
        return req.attributes(T);
    }

    fn device(self: *Query, index: u32) !void {
        if (index > std.math.maxInt(i32) or (self.index != 0 and index != self.index)) return error.InvalidArgument;
        self.index = index;
    }

    fn readIp(self: *const Query, bytes: []const u8) ![]const u8 {
        if ((self.family == p.AF_INET and bytes.len == 4) or (self.family == p.AF_INET6 and bytes.len == 16)) return bytes;
        return error.InvalidArgument;
    }

    fn decode(req: Message, dump: bool) !Query {
        var q: Query = .{};
        switch (req.header.kind) {
            .get_link => {
                const h = try body(req, nl.Link, dump);
                if (h.index < 0) return error.InvalidArgument;
                try q.device(@intCast(h.index));
                var it = try attributes(req, nl.Link);
                while (try it.next()) |a| {
                    if (a.header.kind != @backingInt(nl.Link.Attr.name)) continue;
                    const name = mem.sliceTo(a.bytes, 0);
                    if (q.name != null or name.len == 0 or name.len >= links.name_size or name.len + 1 != a.bytes.len)
                        return error.InvalidArgument;
                    q.name = name;
                }
                if (!dump and q.index == 0 and q.name == null) return error.InvalidArgument;
            },
            .get_address => {
                const h = try body(req, nl.InterfaceAddress, dump);
                q.family = h.family;
                try q.device(h.index);
                var it = try attributes(req, nl.InterfaceAddress);
                while (try it.next()) |a| {
                    const kind: nl.InterfaceAddress.Attr = @fromBackingInt(a.header.kind);
                    if (kind == .address or kind == .local) q.dst = try q.readIp(a.bytes);
                }
                if (!dump and q.dst == null) return error.InvalidArgument;
            },
            .get_route => {
                const h = try body(req, nl.Route, dump);
                q.family = h.family;
                q.table = h.table;
                const bits: u8 = if (h.family == p.AF_INET) 32 else 128;
                if (h.bits > bits or h.source_bits > bits) return error.InvalidArgument;
                var it = try attributes(req, nl.Route);
                while (try it.next()) |a| {
                    const kind: nl.Route.Attr = @fromBackingInt(a.header.kind);
                    switch (kind) {
                        .destination => q.dst = try q.readIp(a.bytes),
                        .source => q.src = try q.readIp(a.bytes),
                        .output, .table => {
                            if (a.bytes.len != 4) return error.InvalidArgument;
                            if (kind == .output) try q.device(try a.value(u32)) else q.table = try a.value(u32);
                        },
                        .input => return error.Unsupported,
                        else => {},
                    }
                }
                if (dump and (q.dst != null or q.src != null or h.bits != 0 or h.source_bits != 0)) return error.Unsupported;
                if (!dump and (q.dst == null or (h.bits != 0 and h.bits != bits) or
                    (h.source_bits != 0 and (q.src == null or h.source_bits != bits)))) return error.InvalidArgument;
            },
            .get_neighbor => {
                const h = try body(req, nl.Neighbor, dump);
                q.family = h.family;
                if (h.index < 0) return error.InvalidArgument;
                try q.device(@intCast(h.index));
                var it = try attributes(req, nl.Neighbor);
                while (try it.next()) |a| {
                    if (a.header.kind == @backingInt(nl.Neighbor.Attr.destination)) q.dst = try q.readIp(a.bytes);
                }
                if (!dump and (q.dst == null or q.index == 0)) return error.InvalidArgument;
            },
            .new_link, .set_link, .del_link, .new_address, .del_address, .new_route, .del_route, .new_neighbor, .del_neighbor => return error.ReadOnly,
            else => return error.Unsupported,
        }
        if (!q.supports(p.AF_INET) and !q.supports(p.AF_INET6)) return error.AddressFamilyUnsupported;
        return q;
    }

    fn supports(self: *const Query, family: u8) bool {
        return self.family == 0 or family == self.family;
    }

    fn matches(self: *const Query, row: *const Row) bool {
        if (self.index != 0 and self.index != row.info.index) return false;
        if (self.name) |name| return mem.eql(u8, name, row.name());
        return true;
    }

    fn destination(self: *const Query, bytes: []const u8) bool {
        return if (self.dst) |ip| mem.eql(u8, ip, bytes) else true;
    }

    fn addresses(self: *const Query, reply: *Reply, row: *const Row, now: u64) !void {
        const address = row.info.config.info.address;
        if (self.supports(p.AF_INET) and address != 0 and self.destination(mem.asBytes(&mem.nativeToBig(u32, address))))
            try reply.address4(row);
        if (self.supports(p.AF_INET6)) {
            for (0..2) |i| {
                const item = row.address6(i) orelse continue;
                if (self.destination(&item.ip.bytes)) try reply.address6(row, item, now);
            }
        }
    }

    fn neighbors(self: *const Query, reply: *Reply, row: *const Row, caches: *const status.Neighbors) !void {
        if (self.supports(p.AF_INET) and row.arp_ip != 0) {
            const ip = mem.nativeToBig(u32, row.arp_ip);
            if (self.destination(mem.asBytes(&ip))) try reply.neighbor(row, mem.asBytes(&ip), row.arp_mac, 2, false);
        }
        if (self.supports(p.AF_INET6)) {
            for (caches.items(row.info.index)) |*item| {
                if (!self.destination(&item.address.bytes)) continue;
                const state: u16 = switch (item.state) {
                    .empty => continue,
                    .incomplete => 1,
                    .reachable => 2,
                    .stale => 4,
                    .delay => 8,
                    .probe => 16,
                    .failed => 32,
                };
                const mac = if (state == 1 or state == 32) null else item.mac;
                try reply.neighbor(row, &item.address.bytes, mac, state, item.address.eql(row.info.ipv6.router));
            }
        }
    }

    fn routes(self: *const Query, reply: *Reply, row: *const Row) !void {
        const lo = row.info.index == links.loopback;
        const main = self.table == 0 or self.table == 254;
        const local = self.table == 0 or self.table == 255;
        if (row.info.flags & 1 == 0) return;
        if (self.supports(p.AF_INET)) {
            const address = row.info.config.info.address;
            if (if (lo) local else main) {
                for (0..2) |i| {
                    const item = row.route4(i) orelse continue;
                    try reply.route4(row, item, address, if (lo) .local else .unicast);
                }
            }
            if (local and address != 0) try reply.route4(row, .{ .destination = address, .bits = 32 }, address, .local);
        }
        if (self.supports(p.AF_INET6)) {
            if (main and !lo) {
                for (0..3) |i| {
                    const item = row.route6(i) orelse continue;
                    const ip = &row.info.ipv6;
                    try reply.route6(row, item, if (i == 0) ip.link else ip.global, .unicast);
                }
            }
            if (local) {
                for (0..2) |i| {
                    const item = row.address6(i) orelse continue;
                    if (item.flags & 0x48 == 0) try reply.route6(row, .{ .destination = item.ip, .bits = 128 }, item.ip, .local);
                }
            }
        }
    }

    fn decodeIp(self: *const Query, bytes: ?[]const u8) Ip {
        if (self.family == p.AF_INET) return .{ .v4 = if (bytes) |b| mem.readInt(u32, b[0..4], .big) else 0 };
        return .{ .v6 = if (bytes) |b| .{ .bytes = b[0..16].* } else .any };
    }

    fn lookup(self: *const Query, reply: *Reply, rows: []const Row) !void {
        // Match the actual send path, including source pinning and the
        // tie breaker used for equal prefixes on independent networks.
        const dest = self.decodeIp(self.dst);
        const src = self.decodeIp(self.src);
        var candidates: [links.capacity]policy.Link = undefined;
        var n: usize = 0;
        for (rows) |*row| {
            if (row.info.index == links.loopback or row.info.flags & 1 == 0) continue;
            const address = &row.info.config.info;
            const prefix: status.Route4 = .{ .bits = address.prefix_len };
            candidates[n] = .{
                .index = row.info.index,
                .address = address.address,
                .mask = prefix.mask(),
                .gateway = address.gateway,
                .ipv6 = &row.info.ipv6,
            };
            n += 1;
        }
        const selected = try policy.select(candidates[0..n], self.index, src, dest);
        const group = if (dest == .v4) groups.multicast(dest.v4) else dest.v6.isMulticast();
        const local_group = group and (self.index == links.loopback or
            (dest == .v4 and self.index == 0 and (n == 0 or ip4.loopback(src.v4))));
        const index = if (policy.loopback(dest) or local_group) links.loopback else selected;
        const row = for (rows) |*r| {
            if (r.info.index == index) break r;
        } else return error.NetworkUnreachable;
        if (dest == .v4) {
            const address = &row.info.config.info;
            const prefix: status.Route4 = .{ .bits = address.prefix_len };
            var route: status.Route4 = .{ .destination = dest.v4, .bits = 32 };
            // A route query has no sending socket. Broadcast permission
            // governs sending only and cannot change the next hop.
            if (try groups.route(index, if (index == links.loopback) 0 else address.address, prefix.mask(), .{ .broadcast_allowed = true }, src.v4, dest.v4, .{ .index = @intCast(index) }, 1)) |path| {
                return reply.route4(row, route, path.source.address, if (path.group) .multicast else .broadcast);
            }
            const source = try ip4.source(src.v4, dest.v4, address.address);
            const hop = ip4.nextHop(dest.v4, address.address, prefix.mask(), address.gateway) catch return error.NetworkUnreachable;
            if (hop != dest.v4) route.gateway = hop;
            try reply.route4(row, route, source, if (ip4.local(dest.v4, address.address)) .local else .unicast);
        } else {
            const config: Config = .{ .info = row.info.ipv6, .index = if (index == links.loopback) links.ethernet else index };
            const local = config.owns(dest.v6);
            const source = try config.source(src.v6, dest.v6, self.index);
            const hop = if (local) dest.v6 else try config.nextHop(dest.v6);
            try reply.route6(row, .{ .destination = dest.v6, .bits = 128, .gateway = if (hop.eql(dest.v6)) .any else hop }, source, if (local) .local else if (group) .multicast else .unicast);
        }
    }

    fn answer(self: *const Query, tables: *const status.Tables, kind: nl.Kind, reply: *Reply) !void {
        const rows = tables.snapshot.items();
        if (!reply.multi and kind == .get_route) return self.lookup(reply, rows);
        const start = reply.used;
        for (rows) |*row| {
            if (!self.matches(row)) continue;
            switch (kind) {
                .get_link => try reply.link(row),
                .get_address => try self.addresses(reply, row, tables.now),
                .get_route => try self.routes(reply, row),
                .get_neighbor => try self.neighbors(reply, row, &tables.neighbors),
                else => unreachable,
            }
            if (!reply.multi and reply.used != start) break;
        }
        if (!reply.multi and reply.used == start) return if (kind == .get_link) error.NoDevice else error.NotFound;
    }
};

fn errno(err: anyerror) p.Errno {
    return switch (err) {
        error.Unsupported => .EOPNOTSUPP,
        error.AddressFamilyUnsupported => .EAFNOSUPPORT,
        error.ReadOnly => .EPERM,
        error.NoDevice => .ENODEV,
        error.NotFound => .ENOENT,
        error.NetworkUnreachable, error.WouldBlock => .ENETUNREACH,
        error.AddressNotAvailable => .EADDRNOTAVAIL,
        else => .EINVAL,
    };
}

fn respond(req: Message, tables: *const status.Tables, reply: *Reply) !void {
    const dump = req.header.flags & nl.Header.dump == nl.Header.dump;
    reply.multi = dump;
    const q = try Query.decode(req, dump);
    try q.answer(tables, req.header.kind, reply);
    if (!dump and req.header.flags & nl.Header.ack != 0) try reply.failure(req, null);
}

/// Decode only complete requests. An invalid outer envelope fails send.
/// A command error is reported to the reader with its original sequence.
pub fn process(bytes: []const u8, tables: *const status.Tables, reply: *Reply) !void {
    if (bytes.len == 0) return error.InvalidArgument;
    if (bytes.len > max_request) return error.MessageTooLarge;
    var input: nl.Messages = .{ .rest = bytes };
    while (try input.next()) |req| {
        if (req.header.flags & nl.Header.request == 0) return error.InvalidArgument;
        reply.sequence = req.header.seq;
        reply.multi = false;
        if (req.header.kind == .noop) {
            if (req.header.flags & nl.Header.ack != 0) try reply.failure(req, null);
        } else {
            respond(req, tables, reply) catch |err| {
                if (err == error.NoBufferSpace) return err;
                try reply.failure(req, errno(err));
            };
        }
        try reply.complete();
    }
}

const t = std.testing;

fn fixture() status.Tables {
    var tables: status.Tables = .{};
    const rows = &tables.snapshot.rows;
    tables.snapshot.count = 1 + links.capacity;
    rows[0] = .{ .info = .{ .index = links.loopback, .flags = 0x49 } };
    rows[0].info.config.info.address = 0x7f000001;
    rows[0].info.config.info.prefix_len = 8;
    for (rows[1..], 0..) |*row, slot| {
        const id = links.indexForSlot(slot);
        row.* = .{ .info = .{ .index = id, .flags = 0x1043 }, .rx_bytes = 0x100001234 };
        const network: u32 = 0x0a000000 | (id << 16);
        row.info.config.info = .{
            .address = network | 0x020f,
            .prefix_len = 16,
            .gateway = network | 2,
            .mac = .{ 2, 1, 2, 3, 4, @intCast(id) },
        };
        row.arp_ip = network | 2;
        row.arp_mac = .{ 2, 0, 5, 0, 6, 2 };
        const n: u16 = @intCast(id);
        const v6 = &row.info.ipv6;
        v6.link_state = .preferred;
        v6.link = Address6.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, n });
        v6.global = Address6.fromWords(.{ 0x2001, 0xdb8, n, 0, 0, 0, 0, 1 });
        v6.prefix = v6.global;
        v6.prefix_len = 64;
        v6.router = Address6.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 0xff });
        v6.global_state = .preferred;
        for (&tables.neighbors.entries[slot], 1..) |*peer, i| {
            peer.* = .{
                .address = Address6.fromWords(.{ 0x2001, 0xdb8, n, 0, 0, 0, 1, @intCast(i) }),
                .state = .reachable,
                .mac = row.arp_mac,
            };
            tables.neighbors.counts[slot] += 1;
        }
    }
    return tables;
}

const Request = extern struct {
    header: nl.Header = .{ .len = 17, .kind = .get_link, .flags = nl.Header.request | nl.Header.dump, .seq = 47 },
    family: u8 = 0,
    padding: [3]u8 = @splat(0),
};

test "full interface, address, route and neighbor dumps fit and end with matching sequence" {
    const tables = fixture();
    const cases = [_]struct { request: nl.Kind, response: nl.Kind, family: u8 = 0, n: usize }{
        .{ .request = .get_link, .response = .new_link, .n = 5 },
        .{ .request = .get_address, .response = .new_address, .n = 14 },
        .{ .request = .get_address, .response = .new_address, .family = p.AF_INET6, .n = 9 },
        .{ .request = .get_route, .response = .new_route, .family = p.AF_INET, .n = 14 },
        .{ .request = .get_route, .response = .new_route, .family = p.AF_INET6, .n = 21 },
        .{ .request = .get_route, .response = .new_route, .n = 35 },
        .{ .request = .get_neighbor, .response = .new_neighbor, .n = 68 },
    };
    for (cases) |case| {
        var request: Request = .{ .family = case.family };
        request.header.kind = case.request;
        var reply = Reply{ .port = 290 };
        try process(mem.asBytes(&request), &tables, &reply);
        try t.expect(reply.count >= 2);
        var received: usize = 0;
        var done: usize = 0;
        while (reply.next < reply.count) : (reply.next += 1) {
            const part = reply.current();
            try t.expect(part.len != 0 and part.len < 2048 and part.len % 4 == 0);
            var it: nl.Messages = .{ .rest = part };
            while (try it.next()) |msg| {
                try t.expectEqual(47, msg.header.seq);
                try t.expectEqual(290, msg.header.port);
                try t.expectEqual(nl.Header.multi, msg.header.flags);
                if (msg.header.kind == .done) {
                    try t.expectEqual(0, try msg.value(i32));
                    try t.expectEqual(case.n, received);
                    done += 1;
                } else {
                    try t.expectEqual(case.response, msg.header.kind);
                    received += 1;
                }
            }
        }
        try t.expectEqual(1, done);
    }
}

test "routing socket reports command errors separately from malformed envelopes" {
    const tables = fixture();
    var req = Request{};
    req.header.kind = .set_link;
    var response: Reply = .{ .port = 12 };
    try process(mem.asBytes(&req), &tables, &response);
    var it: nl.Messages = .{ .rest = response.current() };
    const msg = (try it.next()).?;
    try t.expectEqual(nl.Kind.failure, msg.header.kind);
    try t.expectEqual(p.negErrno(.EPERM), try msg.value(i32));
    try t.expectEqualSlices(u8, mem.asBytes(&req)[0..17], msg.bytes[4..]);
    try t.expectError(error.InvalidArgument, process(mem.asBytes(&req)[0..16], &tables, &response));
    req.header.len = 0;
    try t.expectError(error.InvalidArgument, process(mem.asBytes(&req), &tables, &response));
}

test "a silent no-op after a dump cannot inherit its completion flag" {
    const tables = fixture();
    var commands = [_]Request{ .{}, .{}, .{} };
    commands[1].header = .{ .kind = .noop, .len = 17, .seq = 48, .flags = nl.Header.request };
    commands[2].header = .{ .kind = .noop, .len = 17, .seq = 49, .flags = nl.Header.request | nl.Header.ack };
    var reply: Reply = .{ .port = 12 };
    try process(mem.asBytes(&commands), &tables, &reply);
    var done: usize = 0;
    var ack: usize = 0;
    while (reply.next < reply.count) : (reply.next += 1) {
        var it = nl.Messages{ .rest = reply.current() };
        while (try it.next()) |msg| {
            switch (msg.header.kind) {
                .new_link => try t.expectEqual(47, msg.header.seq),
                .done => {
                    try t.expectEqual(47, msg.header.seq);
                    done += 1;
                },
                .failure => {
                    try t.expectEqual(49, msg.header.seq);
                    try t.expectEqual(0, try msg.value(i32));
                    ack += 1;
                },
                else => return error.UnexpectedReply,
            }
        }
    }
    try t.expectEqual(1, done);
    try t.expectEqual(1, ack);
}

test "IPv4 lookups keep groups on the selected link and reject invalid peers" {
    const tables = fixture();
    const cases = [_]struct { target: u32, kind: nl.Route.RouteKind, gateway: bool = false }{
        .{ .target = 0x0a03020f, .kind = .local },
        .{ .target = 0x0a03020e, .kind = .unicast },
        .{ .target = 0xc0000201, .kind = .unicast, .gateway = true },
        .{ .target = 0xffffffff, .kind = .broadcast },
        .{ .target = 0x0a03ffff, .kind = .broadcast },
        .{ .target = 0xef010203, .kind = .multicast },
    };
    for (cases) |case| {
        const ip = mem.nativeToBig(u32, case.target);
        const q: Query = .{ .family = p.AF_INET, .index = 3, .dst = mem.asBytes(&ip) };
        var reply: Reply = .{ .port = 85 };
        try q.lookup(&reply, tables.snapshot.items());
        try reply.complete();
        var it = nl.Messages{ .rest = reply.current() };
        const msg = (try it.next()).?;
        try t.expectEqual(case.kind, (try msg.value(nl.Route)).kind);
        var attrs = try msg.attributes(nl.Route);
        var gateway = false;
        while (try attrs.next()) |a| {
            if (a.header.kind == @backingInt(nl.Route.Attr.gateway)) {
                try t.expectEqual(0x0a030002, mem.bigToNative(u32, try a.value(u32)));
                gateway = true;
            }
        }
        try t.expectEqual(case.gateway, gateway);
    }
    for ([_]u32{ 0, 0x0a030000, 0x7f000000, 0xf0000000 }) |target| {
        const ip = mem.nativeToBig(u32, target);
        const q: Query = .{ .family = p.AF_INET, .index = 3, .dst = mem.asBytes(&ip) };
        var reply: Reply = .{ .port = 86 };
        try t.expectError(error.NetworkUnreachable, q.lookup(&reply, tables.snapshot.items()));
    }
}
