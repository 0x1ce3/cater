//! Userspace PID 1 owns the serial shell and all supervised children.
//! Block SIGCHLD before forking. The event loop drains coalesced exits
//! and handles bounded local requests without blocking on a client.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const local = cater.local;
const Manager = @import("service_manager.zig").Manager;
const policy = @import("service_policy.zig");

fn nowMs() u64 {
    var ts: p.Timespec = .{};
    if (api.clockGettime(p.CLOCK_MONOTONIC, &ts) != 0) return 0;
    return @intCast(ts.tv_sec * 1000 + @divTrunc(ts.tv_nsec, std.time.ns_per_ms));
}

fn listen() !i32 {
    const address = try local.Address.abstract(cater.service.endpoint);
    const opened = local.socket(p.SOCK_SEQPACKET | p.SOCK_NONBLOCK | p.SOCK_CLOEXEC);
    if (opened < 0) return error.Socket;
    const fd: i32 = @intCast(opened);
    errdefer _ = api.close(fd);
    if (local.bind(fd, &address) != 0 or api.listen(fd, 8) != 0) return error.Bind;
    return fd;
}

fn launchShell(mask: u64) u32 {
    const pid = api.fork();
    if (pid < 0) return 0;
    if (pid > 0) return @intCast(pid);
    const envp = [_:null]?[*:0]const u8{ "PATH=/bin", "TERM=ansi" };
    const args = [_:null]?[*:0]const u8{ "/bin/sh", "--init" };
    _ = api.sigprocmask(p.SIG_SETMASK, &mask, null);
    _ = api.execve("/bin/sh", &args, &envp);
    cater.io.eprint("init: failed to exec /bin/sh\n", .{});
    api.exitGroup(127);
}

fn reclaim(initial: *const p.tty.Termios, code: u8) void {
    // A killed shell cannot restore the terminal or foreground group.
    const mask = p.signalBit(p.SIGTTOU);
    var old: u64 = 0;
    _ = api.sigprocmask(p.SIG_BLOCK, &mask, &old);
    _ = api.tcsetpgrp(0, @intCast(api.getpgid(0)));
    _ = api.tcsetattr(0, p.tty.TCSETSF, initial);
    _ = api.sigprocmask(p.SIG_SETMASK, &old, null);
    cater.io.print("init: /bin/sh exited (code={d}), respawning...\n", .{code});
}

fn reap(manager: *Manager, shell: *u32, initial: *const p.tty.Termios) bool {
    while (true) {
        var status: i32 = 0;
        const child = api.wait4(-1, &status, p.WNOHANG);
        if (child == p.negErrno(.EINTR)) continue;
        if (child <= 0) return false;
        const sig = status & 127;
        const code: u8 = @intCast(if (sig != 0) 128 + sig else (status >> 8) & 255);
        if (child == shell.*) {
            shell.* = 0;
            if (code == policy.poweroff_status) return true;
            reclaim(initial, code);
        } else manager.exited(@intCast(child), code, nowMs());
    }
}

const Clients = struct {
    const capacity = 4;
    fds: [2 + capacity]p.PollFd = @splat(.{ .events = p.POLLIN }),
    expires: [capacity]u64 = @splat(0),

    fn wait(self: *Clients, manager: *Manager, deadline: u64) void {
        var next = deadline;
        const clients = self.fds[2..];
        var space = false;
        for (clients, self.expires) |slot, expiry| {
            if (slot.fd >= 0) next = @min(next, expiry) else space = true;
        }
        const listener = &self.fds[1];
        listener.events = if (space) p.POLLIN else 0;
        const delay = next -| nowMs();
        const timeout: i32 = if (next == std.math.maxInt(u64)) -1 else @intCast(@min(delay, 60_000));
        const count = api.poll(&self.fds, timeout);
        if (count < 0) {
            if (count != p.negErrno(.EINTR)) _ = api.nanosleep(&.{ .tv_nsec = 10_000_000 });
            return;
        }
        const now = nowMs();
        if (self.fds[0].revents & p.POLLIN != 0) {
            var signals: [4]p.SignalFdInfo = undefined;
            _ = cater.events.readSignals(self.fds[0].fd, &signals);
        }
        for (clients, &self.expires) |*slot, *expiry| {
            if (slot.fd < 0) continue;
            if (slot.revents == 0 and now < expiry.*) continue;
            if (slot.revents & p.POLLIN != 0) manager.serve(slot.fd, now);
            _ = api.close(slot.fd);
            slot.fd = -1;
        }
        if (listener.revents & p.POLLIN != 0) {
            for (clients, &self.expires) |*slot, *expiry| {
                if (slot.fd >= 0) continue;
                const fd = local.accept(listener.fd, null, p.SOCK_CLOEXEC | p.SOCK_NONBLOCK);
                if (fd < 0) break;
                slot.fd = @intCast(fd);
                expiry.* = now +| 2000;
            }
        }
    }
};

/// Keep an interactive recovery shell available if configuration fails.
pub fn main(_: []const [:0]const u8) u8 {
    printMotd();
    var initial: p.tty.Termios = .{};
    _ = api.tcgetattr(0, &initial);
    const mask = p.signalBit(p.SIGCHLD);
    var old: u64 = 0;
    var clients: Clients = .{};
    if (api.sigprocmask(p.SIG_BLOCK, &mask, &old) == 0) {
        const fd = api.signalfd(-1, &mask, p.O_NONBLOCK | p.O_CLOEXEC);
        if (fd >= 0) clients.fds[0].fd = @intCast(fd);
    }
    clients.fds[1].fd = listen() catch |err| blk: {
        cater.io.eprint("init: service control unavailable ({s})\n", .{@errorName(err)});
        break :blk -1;
    };
    var manager: Manager = .{};
    if (clients.fds[1].fd >= 0) manager.boot(nowMs());
    var shell: u32 = 0;
    var retry: u64 = 0;
    var shutting_down = false;
    while (true) {
        if (reap(&manager, &shell, &initial)) {
            shutting_down = true;
            for (clients.fds[1..]) |*slot| {
                if (slot.fd >= 0) _ = api.close(slot.fd);
                slot.fd = -1;
            }
            manager.stopAll(nowMs());
        }
        if (shutting_down and manager.idle()) cater.native.debugPoweroff(0);
        const now = nowMs();
        if (!shutting_down and shell == 0 and now >= retry) {
            shell = launchShell(old);
            retry = now +| 250;
        }
        var next = manager.advance(now);
        if (!shutting_down and shell == 0) next = @min(next, retry);
        if (clients.fds[0].fd < 0) next = @min(next, now +| 100);
        clients.wait(&manager, next);
    }
}

fn printMotd() void {
    const fd_rc = cater.posix.open("/etc/motd", p.O_RDONLY, 0);
    if (fd_rc < 0) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = cater.posix.close(fd);

    var buf: [256]u8 = undefined;
    const n = cater.posix.read(fd, &buf);
    if (n > 0) {
        cater.io.writeAll(1, buf[0..@intCast(n)]);
    }
}
