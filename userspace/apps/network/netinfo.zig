//! Userspace interface diagnostics. Read copied snapshots so output never
//! holds a kernel lock or borrows a live device buffer.

const cater = @import("cater");

const std = @import("std");
const links = cater.abi.net_link;
const routes = cater.routes;
const LinkInfo = cater.abi.native.LinkInfo;

fn usage() u8 {
    cater.io.eprint("usage: netinfo [-6|-a] [-i interface] [-r [address]]\n", .{});
    return 2;
}

/// Inspect every live link, or a single interface by name or index.
pub fn main(args: []const [:0]const u8) u8 {
    var v6 = false;
    var both = false;
    var routing = false;
    var target: ?[]const u8 = null;
    var index: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-i")) {
            i += 1;
            if (i >= args.len or index != 0) return usage();
            index = cater.ipv6.zone(args[i]) orelse return usage();
        } else if (!v6 and !both and std.mem.eql(u8, args[i], "-a")) {
            both = true;
        } else if (!v6 and !both and std.mem.eql(u8, args[i], "-6")) {
            v6 = true;
        } else if (!routing and std.mem.eql(u8, args[i], "-r")) {
            routing = true;
        } else if (routing and target == null and !std.mem.startsWith(u8, args[i], "-")) {
            target = args[i];
        } else return usage();
    }
    if (routing) return showRoutes(index, v6, both, target) catch |err| {
        const reason: []const u8 = switch (err) {
            error.NoDevice => "interface unavailable",
            error.NetworkUnreachable => "network unreachable",
            error.AddressNotAvailable => "source address unavailable",
            else => @errorName(err),
        };
        cater.io.eprint("netinfo: route query failed ({s})\n", .{reason});
        return 1;
    };
    if (index == 0 or index == links.loopback) {
        if (!v6 and loopback() != 0) return 1;
        if (v6 or both) {
            var local: LinkInfo = .{};
            if (cater.native.linkInfo(links.loopback, &local) < 0) return 1;
            cater.io.print("lo    ::1/128  ifindex={d}  local {d}\n", .{ links.loopback, local.ipv6.local });
        }
        if (index == links.loopback) return 0;
    }
    if (index != 0) return show(index, both, v6, true);
    for (0..links.capacity) |slot| {
        if (show(links.indexForSlot(slot), both, v6, false) != 0) return 1;
    }
    return 0;
}

fn showRoutes(index: u32, v6: bool, both: bool, target: ?[]const u8) !u8 {
    const p = cater.abi.posix;
    if (target) |literal| {
        if (cater.ipv4.parse(literal)) |address| {
            if (v6) return usage();
            printRoute(try routes.lookup(.{ .v4 = address }, index));
        } else {
            const ip = cater.ipv6.parseScoped(literal) orelse return usage();
            if (ip.address.mapped() != null or (index != 0 and ip.scope != 0 and ip.scope != index)) return usage();
            printRoute(try routes.lookup(.{ .v6 = ip.address }, if (index != 0) index else ip.scope));
        }
        return 0;
    }
    if (index != 0) {
        var info: LinkInfo = .{};
        if (cater.native.linkInfo(index, &info) < 0) return error.NoDevice;
    }
    var rows: [routes.capacity]routes.Route = undefined;
    const family = if (both) p.AF_UNSPEC else if (v6) p.AF_INET6 else p.AF_INET;
    const count = try routes.list(family, index, &rows);
    for (rows[0..count]) |row| printRoute(row);
    return 0;
}

fn printRoute(route: routes.Route) void {
    var address: [39]u8 = undefined;
    var line: [208]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    switch (route.kind) {
        .local, .broadcast, .multicast => writer.print("{s} ", .{@tagName(route.kind)}) catch unreachable,
        else => {},
    }
    if (route.bits == 0) {
        writer.writeAll("default") catch unreachable;
    } else {
        writer.writeAll(route.destination.format(&address)) catch unreachable;
        if (route.bits != @as(u8, if (route.destination == .v4) 32 else 128))
            writer.print("/{d}", .{route.bits}) catch unreachable;
    }
    if (route.gateway) |ip| writer.print(" via {s}", .{ip.format(&address)}) catch unreachable;
    writer.print(" dev {s}", .{links.name(route.index) orelse "?"}) catch unreachable;
    if (route.source) |ip| writer.print(" src {s}", .{ip.format(&address)}) catch unreachable;
    if (route.metric != 0) writer.print(" metric {d}", .{route.metric}) catch unreachable;
    writer.writeByte('\n') catch unreachable;
    cater.io.writeAll(1, writer.buffered());
}

fn show(index: u32, both: bool, v6: bool, required: bool) u8 {
    var link: LinkInfo = .{};
    const rc = cater.native.linkInfo(index, &link);
    if (rc < 0) {
        if (!required and rc == cater.abi.posix.negErrno(.ENODEV)) return 0;
        cater.io.eprint("netinfo: interface {d} unavailable ({d})\n", .{ index, rc });
        return 1;
    }
    const name = links.name(index).?;
    if (!v6) ipv4(name, &link);
    if (v6 or both) return ipv6(name, &link);
    return 0;
}

fn loopback() u8 {
    var local: cater.abi.native.LoopbackInfo = .{};
    const result = cater.native.loopbackInfo(&local);
    if (result < 0) {
        cater.io.eprint("netinfo: loopback unavailable ({d})\n", .{result});
        return 1;
    }
    cater.io.print("lo    127.0.0.1/8  ifindex={d}\n", .{cater.abi.native.loopback_index});
    cater.io.print("  {d} packets  {d} bytes  ICMP {d}  UDP {d}  TCP {d}  dropped {d}\n", .{
        local.packets, local.bytes, local.icmp, local.udp, local.tcp, local.dropped,
    });
    return 0;
}

fn ipv4(name: []const u8, link: *const LinkInfo) void {
    const config = link.config;
    const info = config.info;
    var addr: [15]u8 = undefined;
    var gateway: [15]u8 = undefined;
    const mac = info.mac;
    cater.io.print("{s}  {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}  ifindex={d} irq={d} mtu={d} {s}\n", .{
        name, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], link.index, link.irq, link.mtu, if (link.flags & 1 != 0) @as([]const u8, "up") else "down",
    });
    cater.io.print("  RX {d} frames  TX {d} frames  IRQs {d}\n", .{ info.rx_frames, info.tx_frames, info.interrupts });
    if (config.lease_seconds == 0) {
        cater.io.print("  Waiting for DHCP\n", .{});
        return;
    }
    var dns: [15]u8 = undefined;
    cater.io.print("  DHCP lease {d}s remaining  DNS {s}\n", .{ config.lease_seconds, cater.ipv4.format(config.dns, &dns) });
    cater.io.print("  IPv4 {s}/{d}  gateway {s}\n", .{
        cater.ipv4.format(info.address, &addr), info.prefix_len, cater.ipv4.format(info.gateway, &gateway),
    });
}
fn ipv6(name: []const u8, link: *const LinkInfo) u8 {
    const native = cater.abi.native;
    const format = cater.ipv6.format;
    const info = link.ipv6;
    var buf: [39]u8 = undefined;
    if (info.link_state != .absent) {
        cater.io.print("{s}  {s}%{s}/64  {s}  ifindex={d} mtu={d} hops={d}\n", .{
            name, format(info.link, &buf), name, @tagName(info.link_state), link.index, info.mtu, info.hops,
        });
        if (info.global_state != .absent)
            cater.io.print("  address {s}/64  {s}\n", .{ format(info.global, &buf), @tagName(info.global_state) });
        if (info.prefix_len != 0)
            cater.io.print("  on-link {s}/{d}\n", .{ format(info.prefix, &buf), info.prefix_len });
        if (!info.router.isAny()) cater.io.print("  router {s}%{s}\n", .{ format(info.router, &buf), name });
        if (!info.dns.isAny()) cater.io.print("  DNS {s}\n", .{format(info.dns, &buf)});
    } else cater.io.print("{s}  IPv6 unavailable  ifindex={d}\n", .{ name, link.index });
    cater.io.print("IPv6  TX {d}  RX {d}  local {d}  dropped {d}\n", .{ info.tx, info.rx, info.local, info.dropped });
    cater.io.print("  Echo sent {d} replies {d}  UDP sent {d} received {d} drops {d}\n", .{
        info.echo_requests, info.echo_replies, info.udp_tx, info.udp_rx, info.udp_drops,
    });
    cater.io.print("  Solicitations {d}  router advertisements {d}  duplicates {d}\n", .{
        info.solicitations, info.advertisements, info.duplicates,
    });
    cater.io.print("  MLD queries {d} reports {d} done {d}\n", .{ info.mld_queries, info.mld_reports, info.mld_done });
    var rows: [native.neighbor_capacity]native.Neighbor6 = undefined;
    const count = cater.native.linkNeighbors(link.index, &rows);
    if (count < 0) {
        cater.io.eprint("netinfo: neighbor query failed ({d})\n", .{count});
        return 1;
    }
    for (rows[0..@intCast(count)]) |row| {
        const mac = row.mac;
        cater.io.print("  {s}  {x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}  {s}\n", .{
            format(row.address, &buf), mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], @tagName(row.state),
        });
    }
    return 0;
}
