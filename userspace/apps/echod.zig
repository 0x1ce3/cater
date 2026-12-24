//! Userspace TCP echo server. One epoll loop owns all descriptors by default.
//! Optional fork mode bounds and reaps children, each owning one connection.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

fn usage() u8 {
    cater.io.eprint("usage: echod [-6] [-I interface] [--fork] [port [connections]]\n", .{});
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

/// Serves in the foreground until the optional connection count is reached.
pub fn main(argv: []const [:0]const u8) u8 {
    const opts = cater.LinkOptions.parse(argv[1..]) orelse return usage();
    const v6 = opts.v6;
    const args = opts.args;
    const forked = args.len > 0 and std.mem.eql(u8, args[0], "--fork");
    const params = if (forked) args[1..] else args;
    if (params.len > 2) return usage();
    const port = if (params.len > 0) std.fmt.parseInt(u16, params[0], 10) catch return usage() else 2222;
    const limit = if (params.len > 1) std.fmt.parseInt(u32, params[1], 10) catch return usage() else 0;
    if (port == 0 or (params.len > 1 and limit == 0)) return usage();
    const flags = posix.SOCK_CLOEXEC | (if (forked) 0 else posix.SOCK_NONBLOCK);
    const local = cater.Endpoint.wildcard(v6, port);
    const rc = api.socket(local.family(), posix.SOCK_STREAM | flags, 0);
    if (rc < 0) return fail("socket", rc);
    const server: i32 = @intCast(rc);
    if (opts.index != 0) {
        const selected = api.bindInterface(server, opts.index);
        if (selected < 0) return fail("interface", selected);
    }
    const bound = local.bind(server);
    if (bound < 0) return fail("bind", bound);
    const listening = api.listen(server, 8);
    if (listening < 0) return fail("listen", listening);
    if (forked and api.setReceiveTimeout(server, 500_000) < 0) return 1;
    cater.io.print("echod: listening on {s}:{d} ({s})\n", .{ if (v6) "[::]" else "0.0.0.0", port, if (forked) "fork" else "epoll" });
    if (forked) return serveForked(server, limit);
    const loop = @import("echo_loop.zig");
    var services = [_]loop.Service{.{ .server = server }};
    defer services[0].deinit();
    return loop.serve(&services, limit);
}
