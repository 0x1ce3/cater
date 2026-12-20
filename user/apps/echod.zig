//! Userspace IPv4 echo server. One ppoll loop owns all descriptors by default.
//! Optional fork mode bounds and reaps children, each owning one connection.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: echod [--fork] [port [connections]]\n", .{});
    return 2;
}

fn fail(operation: []const u8, rc: i64) u8 {
    cater.io.eprint("echod: {s} failed ({d})\n", .{ operation, rc });
    return 1;
}

fn echo(fd: i32) u8 {
    defer _ = api.close(fd);
    if (api.setReceiveTimeout(fd, 30_000_000) < 0) return 1;
    var buffer: [1024]u8 = undefined;
    while (true) {
        const n = api.read(fd, &buffer);
        if (n < 0) return fail("read", n);
        if (n == 0) break;
        var sent: usize = 0;
        while (sent < n) {
            const rc = api.write(fd, buffer[sent..@intCast(n)]);
            if (rc <= 0) return fail("write", rc);
            sent += @intCast(rc);
        }
    }
    const rc = api.shutdown(fd, posix.SHUT_WR);
    return if (rc < 0) fail("shutdown", rc) else 0;
}

fn reap(active: *usize, wait: bool, failed: *bool) void {
    while (active.* != 0) {
        var status: i32 = 0;
        const rc = api.wait4(-1, &status, if (wait) 0 else posix.WNOHANG);
        if (rc == 0) break;
        if (rc < 0) {
            failed.* = true;
            active.* = 0;
            break;
        }
        if (status != 0) failed.* = true;
        active.* -= 1;
        if (wait) break;
    }
}

fn serveForked(server: i32, limit: u32) u8 {
    var active: usize = 0;
    var served: usize = 0;
    var failed = false;
    while (limit == 0 or served < limit) {
        reap(&active, active >= 8, &failed);
        const next = api.accept4(server, null, posix.SOCK_CLOEXEC);
        if (next == posix.negErrno(.EAGAIN)) continue;
        if (next < 0) {
            _ = fail("accept", next);
            failed = true;
            break;
        }
        const fd: i32 = @intCast(next);
        const pid = api.fork();
        if (pid == 0) {
            _ = api.close(server);
            api.exitGroup(echo(fd));
        }
        _ = api.close(fd);
        if (pid < 0) {
            _ = fail("fork", pid);
            failed = true;
            break;
        }
        active += 1;
        served += 1;
    }
    _ = api.close(server);
    while (active > 0) reap(&active, true, &failed);
    return @intFromBool(failed);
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
            const n = api.read(self.fd, &self.buffer);
            if (n == posix.negErrno(.EAGAIN)) return true;
            if (n < 0) return error.ReadFailed;
            if (n == 0) {
                if (api.shutdown(self.fd, posix.SHUT_WR) < 0) return error.ShutdownFailed;
                return false;
            }
            self.used = @intCast(n);
        } else {
            const n = api.write(self.fd, self.buffer[self.sent..self.used]);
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

fn serveEvents(server: i32, limit: u32) u8 {
    var clients: [8]Client = @splat(.{});
    var fds: [clients.len + 1]posix.PollFd = undefined;
    var served: usize = 0;
    var failed = false;
    while (true) {
        const now = nowMs();
        var timeout: i32 = -1;
        var slot: ?*Client = null;
        for (&clients, fds[1..]) |*client, *item| {
            item.* = client.interest();
            if (client.fd < 0) {
                slot = client;
                continue;
            }
            const remaining: i32 = @intCast(@max(0, client.expires - now));
            timeout = if (timeout < 0) remaining else @min(timeout, remaining);
        }
        const accepting = limit == 0 or served < limit;
        if (!accepting and timeout < 0) break;
        fds[0] = .{ .fd = if (accepting and slot != null) server else -1, .events = posix.POLLIN };
        const n = api.poll(&fds, timeout);
        if (n < 0) return fail("ppoll", n);
        const stamp = nowMs();
        for (&clients, fds[1..]) |*client, item| {
            if (item.fd < 0) continue;
            const keep = client.service(item.revents, stamp) catch |err| blk: {
                cater.io.eprint("echod: {s}\n", .{@errorName(err)});
                failed = true;
                break :blk false;
            };
            if (!keep) {
                _ = api.close(client.fd);
                client.* = .{};
            }
        }
        if (fds[0].revents & (posix.POLLERR | posix.POLLHUP | posix.POLLNVAL) != 0) return fail("listener", fds[0].revents);
        if (fds[0].revents & posix.POLLIN != 0) {
            const fd = api.accept4(server, null, posix.SOCK_NONBLOCK | posix.SOCK_CLOEXEC);
            if (fd == posix.negErrno(.EAGAIN)) continue;
            if (fd < 0) return fail("accept", fd);
            slot.?.* = .{ .fd = @intCast(fd), .expires = stamp + 30_000 };
            served += 1;
            if (served == limit) _ = api.close(server);
        }
    }
    return @intFromBool(failed);
}

/// Serves in the foreground until the optional connection count is reached.
pub fn main(args: []const [:0]const u8) u8 {
    const forked = args.len > 1 and std.mem.eql(u8, args[1], "--fork");
    const params = args[if (forked) @as(usize, 2) else 1..];
    if (params.len > 2) return usage();
    const port = if (params.len > 0) std.fmt.parseInt(u16, params[0], 10) catch return usage() else 2222;
    const limit = if (params.len > 1) std.fmt.parseInt(u32, params[1], 10) catch return usage() else 0;
    if (port == 0 or (params.len > 1 and limit == 0)) return usage();
    const flags = posix.SOCK_CLOEXEC | (if (forked) 0 else posix.SOCK_NONBLOCK);
    const rc = api.socket(posix.AF_INET, posix.SOCK_STREAM | flags, 0);
    if (rc < 0) return fail("socket", rc);
    const server: i32 = @intCast(rc);
    const bound = api.bind(server, &posix.SockAddrIn.init(0, port));
    if (bound < 0) return fail("bind", bound);
    const listening = api.listen(server, 8);
    if (listening < 0) return fail("listen", listening);
    if (forked and api.setReceiveTimeout(server, 500_000) < 0) return 1;
    cater.io.print("echod: listening on 0.0.0.0:{d} ({s})\n", .{ port, if (forked) "fork" else "ppoll" });
    return if (forked) serveForked(server, limit) else serveEvents(server, limit);
}
