//! Userspace event loop shared by echod, udpechod and muxd. Each client owns one
//! unsent prefix. The loop only waits for the direction that can progress.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

/// Hold the reply source and destination until a nonblocking send succeeds.
pub const Datagram = struct {
    info: union(enum) { v4: cater.udp.Info, v6: cater.udp6.Info } = .{ .v4 = .{} },
    bytes: [cater.abi.native.udp_max_payload]u8 = undefined,
    pending: ?usize = null,
    replies: usize = 0,

    /// Enable destination and interface metadata for unicast replies.
    pub fn prepare(self: *Datagram, fd: i32, v6: bool) i64 {
        const enabled: i32 = 1;
        self.info = if (v6) .{ .v6 = .{} } else .{ .v4 = .{} };
        return api.setsockopt(fd, if (v6) posix.IPPROTO_IPV6 else posix.IPPROTO_IP, if (v6) posix.IPV6_RECVPKTINFO else posix.IP_PKTINFO, std.mem.asBytes(&enabled));
    }

    /// Process at most one datagram for the current readiness notification.
    pub fn service(self: *Datagram, fd: i32) i64 {
        switch (self.info) {
            .v4 => |*info| return self.reply(cater.udp, info, fd),
            .v6 => |*info| return self.reply(cater.udp6, info, fd),
        }
    }

    fn reply(self: *Datagram, comptime udp: type, info: *udp.Info, fd: i32) i64 {
        if (self.pending == null) {
            const n = udp.receive(fd, &self.bytes, info, 0);
            if (n == posix.negErrno(.EAGAIN)) return 0;
            if (n < 0) return n;
            if (info.flags != 0 or info.peer == null or info.packet == null) return posix.negErrno(.EIO);
            self.pending = @intCast(n);
        }
        // A zero-byte packet still needs a reply. Keep the original source
        // with its bytes across nonblocking address resolution.
        const count = self.pending.?;
        const sent = udp.send(fd, &info.peer.?, self.bytes[0..count], .{ .source = info.packet }, 0);
        if (sent == posix.negErrno(.EAGAIN)) return 0;
        if (sent < 0) return sent;
        if (sent != count) return posix.negErrno(.EIO);
        self.pending = null;
        self.replies += 1;
        return 0;
    }
};

/// A listener and optional UDP echo endpoint in one address family.
pub const Service = struct {
    server: i32 = -1,
    udp: i32 = -1,
    packet: Datagram = .{},

    /// Drop both descriptors after removing them from the wait set.
    pub fn deinit(self: *Service) void {
        if (self.server >= 0) _ = api.close(self.server);
        if (self.udp >= 0) _ = api.close(self.udp);
        self.* = .{};
    }
};

fn fail(name: []const u8, operation: []const u8, code: i64) u8 {
    cater.io.eprint("{s}: {s} failed ({d})\n", .{ name, operation, code });
    return 1;
}

fn nowMs() i64 {
    var ts: posix.Timespec = .{};
    if (api.clockGettime(posix.CLOCK_MONOTONIC, &ts) < 0) return 0;
    return ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

const Client = struct {
    fd: i32 = -1,
    expires: i64 = 0,
    buffer: [2048]u8 = undefined,
    sent: usize = 0,
    used: usize = 0,

    fn interest(self: *const Client) posix.PollFd {
        // Apply backpressure independently. Never overwrite an unsent suffix.
        return .{ .fd = self.fd, .events = if (self.used != 0) posix.POLLOUT else posix.POLLIN };
    }

    fn service(self: *Client, events: u16, now: i64) !bool {
        if (events & (posix.POLLERR | posix.POLLNVAL) != 0) return error.SocketError;
        if (events == 0) return if (now >= self.expires) error.IdleTimeout else true;
        if (self.used == 0) {
            const parts = [_]posix.IoVec{posix.IoVec.output(&self.buffer)};
            var message = posix.MsgHdr.init(&parts);
            const n = api.recvmsg(self.fd, &message, 0);
            if (n == posix.negErrno(.EAGAIN)) return true;
            if (n < 0) return error.ReadFailed;
            if (n == 0) {
                if (api.shutdown(self.fd, posix.SHUT_WR) < 0) return error.ShutdownFailed;
                return false;
            }
            self.used = @intCast(n);
        } else {
            const parts = [_]posix.IoVec{posix.IoVec.input(self.buffer[self.sent..self.used])};
            const n = api.sendmsg(self.fd, &posix.MsgHdr.init(&parts), posix.MSG_NOSIGNAL);
            if (n == posix.negErrno(.EAGAIN)) return true;
            if (n <= 0) return error.WriteFailed;
            self.sent += @intCast(n);
            if (self.sent == self.used) {
                self.sent = 0;
                self.used = 0;
            }
        }
        self.expires = now + 30_000;
        return true;
    }
};

/// Serve one or two families. A quit command stops admission and drains
/// active clients and UDP replies already accepted by the event loop.
pub fn serve(services: []Service, limit: u32) u8 {
    std.debug.assert(services.len == 1 or services.len == 2);
    const multiplex = services[0].udp >= 0;
    const name = if (multiplex) "muxd" else "echod";
    var draining = false;
    var clients: [8]Client = @splat(.{});
    // Keep a stable epoll slot for each listener, datagram socket and stdin.
    const control = 4;
    const start = control + 1;
    var fds: [clients.len + start]posix.PollFd = @splat(.{});
    var watches = cater.events.WaitSet(fds.len).init() catch return fail(name, "epoll_create1", -1);
    defer watches.deinit();
    var served: usize = 0;
    var next_service: usize = 0;
    var failed = false;
    while (true) {
        const now = nowMs();
        var timeout: i32 = -1;
        var free: usize = 0;
        for (&clients, fds[start..]) |*client, *item| {
            item.* = client.interest();
            if (client.fd < 0) {
                free += 1;
                continue;
            }
            const remaining: i32 = @intCast(@max(0, client.expires - now));
            timeout = if (timeout < 0) remaining else @min(timeout, remaining);
        }
        var pending = false;
        for (services, 0..) |*service, i| {
            const sending = service.packet.pending != null;
            pending = pending or sending;
            fds[2 * i] = .{ .fd = if (!draining and free != 0) service.server else -1, .events = posix.POLLIN };
            fds[2 * i + 1] = .{ .fd = if (draining and !sending) -1 else service.udp, .events = if (sending) posix.POLLOUT else posix.POLLIN };
        }
        if (draining and timeout < 0 and !pending) break;
        fds[control] = .{ .fd = if (multiplex and !draining) 0 else -1, .events = posix.POLLIN };
        const n = watches.wait(&fds, timeout);
        if (n < 0) return fail(name, "epoll", n);
        const stamp = nowMs();
        if (fds[control].revents != 0) {
            var command: [64]u8 = undefined;
            if (fds[control].revents & (posix.POLLERR | posix.POLLNVAL) != 0) return fail(name, "stdin", fds[control].revents);
            const len = api.read(0, &command);
            if (len < 0) return fail(name, "read", len);
            if (len == 0 or std.mem.indexOfScalar(u8, command[0..@intCast(len)], 'q') != null) draining = true;
        }
        for (services, 0..) |*service, i| {
            const item = fds[2 * i + 1];
            if (item.revents == 0 or (draining and service.packet.pending == null)) continue;
            if (item.revents & (posix.POLLERR | posix.POLLNVAL | posix.POLLHUP) != 0) return fail(name, "UDP", item.revents);
            const rc = service.packet.service(item.fd);
            if (rc < 0) return fail(name, "UDP echo", rc);
        }
        for (&clients, fds[start..], start..) |*client, item, index| {
            if (item.fd < 0) continue;
            const keep = client.service(item.revents, stamp) catch |err| blk: {
                cater.io.eprint("{s}: {s}\n", .{ name, @errorName(err) });
                failed = true;
                break :blk false;
            };
            if (!keep) {
                const rc = watches.remove(index);
                if (rc < 0) return fail(name, "client removal", rc);
                _ = api.close(client.fd);
                client.* = .{};
            }
        }
        // Alternate priority if both queues compete for the last slot.
        const first = next_service;
        for (0..services.len) |offset| {
            if (draining) break;
            const i = (first + offset) % services.len;
            const service = &services[i];
            const item = fds[2 * i];
            if (item.revents & (posix.POLLERR | posix.POLLHUP | posix.POLLNVAL) != 0) return fail(name, "listener", item.revents);
            if (item.revents & posix.POLLIN == 0) continue;
            const slot = for (&clients) |*client| {
                if (client.fd < 0) break client;
            } else break;
            const fd = api.accept4(service.server, null, posix.SOCK_NONBLOCK | posix.SOCK_CLOEXEC);
            if (fd == posix.negErrno(.EAGAIN)) continue;
            if (fd < 0) return fail(name, "accept", fd);
            slot.* = .{ .fd = @intCast(fd), .expires = stamp + 30_000 };
            next_service = (i + 1) % services.len;
            served += 1;
            if (served == limit) draining = true;
        }
        if (draining) {
            for (services, 0..) |*service, i| {
                if (service.server < 0) continue;
                const rc = watches.remove(2 * i);
                if (rc < 0) return fail(name, "listener removal", rc);
                _ = api.close(service.server);
                service.server = -1;
            }
        }
    }
    if (multiplex) {
        var replies: usize = 0;
        for (services) |*service| replies += service.packet.replies;
        var stats: cater.abi.native.IoStats = .{};
        if (cater.native.ioStats(&stats) != 0) return 1;
        cater.io.print("muxd: streams={d} datagrams={d} sleeps={d} wakes={d} timeouts={d}\n", .{ served, replies, stats.sleeps, stats.notifications, stats.timeouts });
    }
    return @intFromBool(failed);
}
