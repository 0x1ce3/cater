//! Userspace event loop shared by echod, udpechod and muxd. Each client owns one
//! unsent prefix. The loop only waits for the direction that can progress.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

/// Own one reply, including its local address, across a nonblocking retry.
pub const Datagram = struct {
    info: cater.udp.Info = .{},
    bytes: [cater.abi.native.udp_max_payload]u8 = undefined,
    pending: ?usize = null,
    replies: usize = 0,

    /// Enable just the packet-info record needed to reply from the addressed alias.
    pub fn prepare(fd: i32) i64 {
        const enabled: i32 = 1;
        return api.setsockopt(fd, posix.IPPROTO_IP, posix.IP_PKTINFO, std.mem.asBytes(&enabled));
    }

    /// Process at most one packet, retaining the original controls on EAGAIN.
    pub fn service(self: *Datagram, fd: i32) i64 {
        if (self.pending == null) {
            const n = cater.udp.receive(fd, &self.bytes, &self.info, 0);
            if (n == posix.negErrno(.EAGAIN)) return 0;
            if (n < 0) return n;
            if (self.info.flags != 0 or self.info.peer == null or self.info.packet == null) return posix.negErrno(.EIO);
            self.pending = @intCast(n);
        }
        // A zero-byte packet still needs a reply. Keep the original source
        // with its bytes across nonblocking address resolution.
        const count = self.pending.?;
        const sent = cater.udp.send(fd, &self.info.peer.?, self.bytes[0..count], .{ .source = self.info.packet }, 0);
        if (sent == posix.negErrno(.EAGAIN)) return 0;
        if (sent < 0) return sent;
        if (sent != count) return posix.negErrno(.EIO);
        self.pending = null;
        self.replies += 1;
        return 0;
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

/// Serve TCP with an optional UDP socket and stdin control channel.
/// A quit command stops admission and lets active clients finish.
pub fn serve(server: i32, limit: u32, udp: ?i32) u8 {
    const name = if (udp != null) "muxd" else "echod";
    var packet: Datagram = .{};
    var draining = false;
    var clients: [8]Client = @splat(.{});
    var fds: [clients.len + 3]posix.PollFd = undefined;
    var watches = cater.events.WaitSet(fds.len).init() catch return fail(name, "epoll_create1", -1);
    defer watches.deinit();
    var served: usize = 0;
    var failed = false;
    while (true) {
        const now = nowMs();
        var timeout: i32 = -1;
        var slot: ?*Client = null;
        for (&clients, fds[3..]) |*client, *item| {
            item.* = client.interest();
            if (client.fd < 0) {
                slot = client;
                continue;
            }
            const remaining: i32 = @intCast(@max(0, client.expires - now));
            timeout = if (timeout < 0) remaining else @min(timeout, remaining);
        }
        const accepting = !draining and (limit == 0 or served < limit);
        if (!accepting and timeout < 0 and packet.pending == null) break;
        fds[0] = .{ .fd = if (accepting and slot != null) server else -1, .events = posix.POLLIN };
        fds[1] = .{ .fd = if (draining and packet.pending == null) -1 else udp orelse -1, .events = if (packet.pending != null) posix.POLLOUT else posix.POLLIN };
        fds[2] = .{ .fd = if (udp != null and !draining) 0 else -1, .events = posix.POLLIN };
        const n = watches.wait(&fds, timeout);
        if (n < 0) return fail(name, "epoll", n);
        const stamp = nowMs();
        if (fds[2].revents != 0) {
            var command: [64]u8 = undefined;
            if (fds[2].revents & (posix.POLLERR | posix.POLLNVAL) != 0) return fail(name, "stdin", fds[2].revents);
            const len = api.read(0, &command);
            if (len < 0) return fail(name, "read", len);
            if (len == 0 or std.mem.indexOfScalar(u8, command[0..@intCast(len)], 'q') != null) {
                draining = true;
                const rc = watches.remove(0);
                if (rc < 0) return fail(name, "listener removal", rc);
                _ = api.close(server);
            }
        }
        if (fds[1].revents != 0 and (!draining or packet.pending != null)) {
            if (fds[1].revents & (posix.POLLERR | posix.POLLNVAL | posix.POLLHUP) != 0) return fail(name, "UDP", fds[1].revents);
            const rc = packet.service(fds[1].fd);
            if (rc < 0) return fail(name, "UDP echo", rc);
        }
        for (&clients, fds[3..], 3..) |*client, item, index| {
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
        if (draining) continue;
        if (fds[0].revents & (posix.POLLERR | posix.POLLHUP | posix.POLLNVAL) != 0) return fail(name, "listener", fds[0].revents);
        if (fds[0].revents & posix.POLLIN != 0) {
            const fd = api.accept4(server, null, posix.SOCK_NONBLOCK | posix.SOCK_CLOEXEC);
            if (fd == posix.negErrno(.EAGAIN)) continue;
            if (fd < 0) return fail(name, "accept", fd);
            slot.?.* = .{ .fd = @intCast(fd), .expires = stamp + 30_000 };
            served += 1;
            if (served == limit) {
                const rc = watches.remove(0);
                if (rc < 0) return fail(name, "listener removal", rc);
                _ = api.close(server);
            }
        }
    }
    if (udp != null) {
        var stats: cater.abi.native.IoStats = .{};
        if (cater.native.ioStats(&stats) != 0) return 1;
        cater.io.print("muxd: streams={d} datagrams={d} sleeps={d} wakes={d} timeouts={d}\n", .{ served, packet.replies, stats.sleeps, stats.notifications, stats.timeouts });
    }
    return @intFromBool(failed);
}
