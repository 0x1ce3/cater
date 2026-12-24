//! Userspace Internet endpoints. The address and zone are owned values.
//! Helpers select one Linux socket family without retaining application
//! pointers, changing descriptor flags or invoking a name resolver.
const abi = @import("cater_abi");
const p = abi.posix;
const api = @import("posix.zig");
const ipv6 = @import("ipv6.zig");

/// A numeric destination or wildcard in its exact Linux representation.
pub const Endpoint = union(enum) {
    v4: p.SockAddrIn,
    v6: p.SockAddrIn6,

    /// Encode a host-order IPv4 address and port.
    pub fn init4(address: u32, port: u16) Endpoint {
        return .{ .v4 = .init(address, port) };
    }

    /// Encode an IPv6 address, host-order port and interface zone.
    pub fn init6(address: abi.ipv6.Address, port: u16, scope: u32) Endpoint {
        return .{ .v6 = .init(address, port, scope) };
    }

    /// Construct a listener on all addresses of one family.
    pub fn wildcard(v6: bool, port: u16) Endpoint {
        return if (v6) init6(.any, port, 0) else init4(0, port);
    }

    /// Accept an IPv4 literal or a scoped IPv6 literal without brackets.
    pub fn parse(host: []const u8, port: u16) ?Endpoint {
        if (@import("ipv4.zig").parse(host)) |ip| return init4(ip, port);
        const ip = ipv6.parseScoped(host) orelse return null;
        if (ip.address.mapped() != null) return null;
        return init6(ip.address, port, ip.scope);
    }

    /// Address family for socket creation.
    pub fn family(self: Endpoint) u32 {
        return if (self == .v6) p.AF_INET6 else p.AF_INET;
    }

    /// Bind a socket created with the matching family.
    pub fn bind(self: *const Endpoint, fd: i32) i64 {
        return switch (self.*) {
            .v4 => |*addr| api.bind(fd, addr),
            .v6 => |*addr| api.bind6(fd, addr),
        };
    }

    /// Connect a stream or select a default datagram peer.
    pub fn connect(self: *const Endpoint, fd: i32) i64 {
        return switch (self.*) {
            .v4 => |*addr| api.connect(fd, addr),
            .v6 => |*addr| api.connect6(fd, addr),
        };
    }

    /// Return the host-order port currently assigned to this connection.
    pub fn localPort(self: Endpoint, fd: i32) !u16 {
        if (self == .v6) {
            var name: p.SockAddrIn6 = undefined;
            if (api.getsockname6(fd, &name) < 0) return error.LocalAddress;
            return name.portValue();
        }
        var name: p.SockAddrIn = undefined;
        if (api.getsockname(fd, &name) < 0) return error.LocalAddress;
        return name.portValue();
    }
};

/// Shared command prefix. Remaining arguments are borrowed from argv.
pub const LinkOptions = struct {
    index: u32 = 0,
    v6: bool = false,
    args: []const [:0]const u8,

    /// Consume -I and -6 in either order, rejecting missing values and repeats.
    pub fn parse(args: []const [:0]const u8) ?LinkOptions {
        const mem = @import("std").mem;
        var out = LinkOptions{ .args = args };
        while (out.args.len > 0) {
            if (mem.eql(u8, out.args[0], "-6")) {
                if (out.v6) return null;
                out.v6 = true;
                out.args = out.args[1..];
            } else if (mem.eql(u8, out.args[0], "-I")) {
                if (out.index != 0 or out.args.len < 2) return null;
                out.index = ipv6.zone(out.args[1]) orelse return null;
                out.args = out.args[2..];
            } else break;
        }
        return out;
    }
};
