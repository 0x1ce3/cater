//! Layer 3 Linux network records. Render an immutable, bounded inventory
//! outside the network mutex. No access to drivers or live tasks is needed.

const std = @import("std");
const Writer = std.Io.Writer;
const Kind = @import("key.zig").Kind;
const links = @import("cater_abi").net_link;
const Address = @import("cater_abi").ipv6.Address;

/// Format a single immutable inventory without reaching the network stack.
pub fn Renderer(comptime Row: type) type {
    return struct {
        /// Thirteen IPv6 routes are the largest report at full occupancy.
        pub const capacity = 2048;

        fn hexAddress(w: *Writer, ip: Address) !void {
            const digits = "0123456789abcdef";
            var buf: [32]u8 = undefined;
            for (ip.bytes, 0..) |byte, index| {
                buf[index * 2] = digits[byte >> 4];
                buf[index * 2 + 1] = digits[byte & 15];
            }
            try w.writeAll(&buf);
        }

        fn devices(w: *Writer, rows: []const Row) !void {
            try w.writeAll("Inter-|   Receive                                                |  Transmit\n" ++
                " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed\n");
            for (rows) |*row| {
                const config = &row.info.config.info;
                try w.print("{s:>6}: {d:>7} {d:>7} 0 0 0 0 0 {d} {d:>7} {d:>7} 0 0 0 0 0 0\n", .{
                    row.name(), row.rx_bytes, config.rx_frames, row.multicast, row.tx_bytes, config.tx_frames,
                });
            }
        }

        fn neighbors(w: *Writer, rows: []const Row) !void {
            try w.writeAll("IP address       HW type     Flags       HW address            Mask     Device\n");
            for (rows) |*row| {
                const ip = row.arp_ip;
                if (ip == 0) continue;
                const mac = &row.arp_mac;
                var storage: [15]u8 = undefined;
                const address = std.fmt.bufPrint(&storage, "{d}.{d}.{d}.{d}", .{ ip >> 24, ip >> 16 & 255, ip >> 8 & 255, ip & 255 }) catch unreachable;
                try w.print("{s:<16} 0x1         0x2         {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}     *        {s}\n", .{
                    address, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], row.name(),
                });
            }
        }

        fn routes4(w: *Writer, rows: []const Row) !void {
            try w.writeAll("Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n");
            for (rows) |*row| {
                for (0..2) |position| {
                    const route = row.route4(position) orelse continue;
                    // IPv4 proc records display network bytes as native u32 words.
                    try w.print("{s}\t{X:0>8}\t{X:0>8}\t{s}\t0\t0\t{d}\t{X:0>8}\t0\t0\t0\n", .{
                        row.name(),                                 std.mem.nativeToBig(u32, route.destination), std.mem.nativeToBig(u32, route.gateway),
                        if (route.gateway == 0) "0001" else "0003", row.metric(),                                std.mem.nativeToBig(u32, route.mask()),
                    });
                }
            }
        }

        fn addresses6(w: *Writer, rows: []const Row) !void {
            for (rows) |*row| {
                for (0..2) |position| {
                    const address = row.address6(position) orelse continue;
                    try hexAddress(w, address.ip);
                    try w.print(" {x:0>2} {x:0>2} {x:0>2} {x:0>2} {s:>8}\n", .{
                        row.info.index, address.prefix, address.scope, address.flags, row.name(),
                    });
                }
            }
        }

        fn routes6(w: *Writer, rows: []const Row) !void {
            for (rows) |*row| {
                for (0..3) |position| {
                    const route = row.route6(position) orelse continue;
                    try hexAddress(w, route.destination);
                    try w.print(" {x:0>2} 00000000000000000000000000000000 00 ", .{route.bits});
                    try hexAddress(w, route.gateway);
                    const flags: u32 = if (!route.gateway.isAny()) 3 else if (route.bits == 128) 5 else 1;
                    try w.print(" {x:0>8} 00000000 00000000 {x:0>8} {s:>8}\n", .{ row.metric(), flags, row.name() });
                }
            }
        }

        /// Render one complete file or report a short destination.
        pub fn render(kind: Kind, w: *Writer, rows: []const Row) Writer.Error!void {
            return switch (kind) {
                .dev => devices(w, rows),
                .arp => neighbors(w, rows),
                .route => routes4(w, rows),
                .if_inet6 => addresses6(w, rows),
                .ipv6_route => routes6(w, rows),
                else => unreachable,
            };
        }

        const t = std.testing;

        fn fixture() Row {
            const max = std.math.maxInt(u64);
            var row: Row = .{
                .info = .{ .index = 3, .flags = 0x1043 },
                .rx_bytes = max,
                .tx_bytes = max,
                .multicast = max,
                .arp_ip = 0x0a2a0102,
                .arp_mac = .{ 0x52, 0x54, 0, 0x0a, 0x2a, 2 },
            };
            row.info.config.info = .{
                .address = 0x0a2a012a,
                .prefix_len = 16,
                .gateway = row.arp_ip,
                .rx_frames = max,
                .tx_frames = max,
            };
            row.info.ipv6 = .{
                .link = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 42 }),
                .link_state = .preferred,
                .global = Address.fromWords(.{ 0xfec1, 0, 0, 0, 0, 0, 0, 42 }),
                .global_state = .deprecated,
                .prefix = Address.fromWords(.{ 0xfec1, 0xff, 0x12ff, 0, 0, 0, 0, 1 }),
                .prefix_len = 41,
                .router = Address.fromWords(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 2 }),
            };
            return row;
        }

        test "network records preserve byte order, IPv6 scope, DAD and route state" {
            var row = fixture();
            var buf: [capacity]u8 = undefined;
            var w: Writer = .fixed(&buf);
            try render(.arp, &w, &.{row});
            try t.expect(std.mem.indexOf(u8, w.buffered(), "10.42.1.2") != null);
            try t.expect(std.mem.endsWith(u8, w.buffered(), "52:54:00:0a:2a:02     *        eth1\n"));
            w.end = 0;
            try render(.route, &w, &.{row});
            const network = if (std.mem.nativeToBig(u32, 1) == 1) "0A2A0000" else "00002A0A";
            try t.expect(std.mem.indexOf(u8, w.buffered(), network) != null);
            try t.expect(std.mem.indexOf(u8, w.buffered(), "\t0003\t0\t0\t1\t00000000") != null);
            w.end = 0;
            try render(.if_inet6, &w, &.{row});
            try t.expect(std.mem.indexOf(u8, w.buffered(), "fe80000000000000000000000000002a 03 40 20 80") != null);
            try t.expect(std.mem.indexOf(u8, w.buffered(), "fec1000000000000000000000000002a 03 40 00 20") != null);
            w.end = 0;
            try render(.ipv6_route, &w, &.{row});
            try t.expect(std.mem.indexOf(u8, w.buffered(), "fec100ff128000000000000000000000 29 ") != null);
            try t.expect(std.mem.indexOf(u8, w.buffered(), "fe800000000000000000000000000002 00000001") != null);
            row.info.ipv6.link_state = .duplicate;
            try t.expectEqual(0xc8, row.address6(0).?.flags);
            try t.expect(row.route6(0) == null and row.route6(2) == null);
            row.info.flags = 0;
            try t.expect(row.route4(0) == null and row.route4(1) == null);
        }

        test "full link reports fit one open snapshot including 64 bit counters" {
            var rows: [links.capacity + 1]Row = @splat(fixture());
            rows[0].info.index = links.loopback;
            for (rows[1..], 0..) |*row, slot| row.info.index = links.indexForSlot(slot);
            var buf: [capacity]u8 = undefined;
            for (Kind.net.fixed()) |kind| {
                var w: Writer = .fixed(&buf);
                try render(kind, &w, &rows);
                try t.expect(std.mem.indexOf(u8, w.buffered(), "eth3") != null);
                if (kind == .dev) try t.expectEqual(25, std.mem.count(u8, w.buffered(), "18446744073709551615"));
                if (kind == .ipv6_route) try t.expectEqual(13, std.mem.count(u8, w.buffered(), "\n"));
                var short: Writer = .fixed(buf[0 .. w.end - 1]);
                try t.expectError(error.WriteFailed, render(kind, &short, &rows));
            }
        }
    };
}
