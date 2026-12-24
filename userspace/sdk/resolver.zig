//! Userspace DNS transport over connected UDP with TCP fallback. The
//! caller chooses the address record and resolver independently. One
//! lookup owns its descriptors and bounded buffers until completion.
const abi = @import("cater_abi");
const posix_wrap = @import("posix.zig");
const Endpoint = @import("inet.zig").Endpoint;
const native = abi.native;
const dns = @import("dns.zig");

/// Ask the same server over TCP only after a matching truncated reply.
pub fn lookup(comptime T: type, host: []const u8, peer: Endpoint) !T {
    return lookupOn(T, host, peer, 0);
}

/// Use the same outgoing device for the initial question and TCP retry.
pub fn lookupOn(comptime T: type, host: []const u8, peer: Endpoint, index: u32) !T {
    var clock: abi.posix.Timespec = .{};
    if (posix_wrap.clockGettime(abi.posix.CLOCK_MONOTONIC, &clock) < 0) return error.ClockUnavailable;
    const id: u16 = @truncate(@as(u64, @bitCast(clock.tv_nsec ^ clock.tv_sec)));
    var request: [512]u8 = undefined;
    var reply: [native.udp_max_payload]u8 = undefined;
    const packet = try dns.question(T, host, id, &request);
    const p = abi.posix;
    const rc = posix_wrap.socket(peer.family(), p.SOCK_DGRAM | p.SOCK_CLOEXEC, p.IPPROTO_UDP);
    if (rc < 0) return error.NetworkUnavailable;
    const fd: i32 = @intCast(rc);
    defer _ = posix_wrap.close(fd);
    if (index != 0 and posix_wrap.bindInterface(fd, index) < 0) return error.NetworkUnavailable;
    if (peer.connect(fd) < 0) return error.NetworkUnavailable;
    const sent = posix_wrap.write(fd, packet);
    if (sent == p.negErrno(.ETIMEDOUT)) return error.TimedOut;
    if (sent == p.negErrno(.EBUSY)) return error.Busy;
    if (sent != packet.len) return error.NetworkUnavailable;
    for (0..4) |_| {
        const n = posix_wrap.read(fd, &reply);
        if (n == p.negErrno(.EAGAIN)) return error.TimedOut;
        if (n < 0) return error.NetworkUnavailable;
        if (n < 2 or reply[0] != packet[0] or reply[1] != packet[1]) continue;
        return dns.resultFor(T, packet, reply[0..@intCast(n)]) catch |err| switch (err) {
            error.Truncated => lookupTcp(T, &peer, packet, index),
            else => err,
        };
    }
    return error.TimedOut;
}

fn readExact(fd: i32, buffer: []u8) !void {
    var used: usize = 0;
    while (used < buffer.len) {
        const n = posix_wrap.read(fd, buffer[used..]);
        if (n == abi.posix.negErrno(.EAGAIN)) return error.TimedOut;
        if (n < 0) return error.NetworkUnavailable;
        if (n == 0) return error.Malformed;
        used += @intCast(n);
    }
}

// DNS over TCP uses a two-byte network-order length. Bound stack use and
// consume exactly one response even when the prefix crosses segment boundaries.
noinline fn lookupTcp(comptime T: type, peer: *const Endpoint, query: []const u8, index: u32) !T {
    const mem = @import("std").mem;
    const p = abi.posix;
    const rc = posix_wrap.socket(peer.family(), p.SOCK_STREAM | p.SOCK_CLOEXEC, 0);
    if (rc < 0) return error.NetworkUnavailable;
    const fd: i32 = @intCast(rc);
    defer _ = posix_wrap.close(fd);
    if (index != 0 and posix_wrap.bindInterface(fd, index) < 0) return error.NetworkUnavailable;
    if (peer.connect(fd) != 0) return error.NetworkUnavailable;
    if (posix_wrap.setReceiveTimeout(fd, 2_000_000) < 0) return error.NetworkUnavailable;
    var request: [514]u8 = undefined;
    mem.writeInt(u16, request[0..2], @intCast(query.len), .big);
    @memcpy(request[2..][0..query.len], query);
    var sent: usize = 0;
    while (sent < query.len + 2) {
        const n = posix_wrap.write(fd, request[sent .. query.len + 2]);
        if (n <= 0) return error.NetworkUnavailable;
        sent += @intCast(n);
    }
    var prefix: [2]u8 = undefined;
    try readExact(fd, &prefix);
    const len = mem.readInt(u16, &prefix, .big);
    var response: [4096]u8 = undefined;
    if (len < 12) return error.Malformed;
    if (len > response.len) return error.ResponseTooLarge;
    try readExact(fd, response[0..len]);
    return dns.resultFor(T, query, response[0..len]);
}
