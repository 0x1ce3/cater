//! Userspace deadline supervisor. Block signals before fork, restore them
//! in the child and consume them synchronously in the parent. Only the
//! parent owns the deadline and reaps its single direct child.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const options = @import("timeout_args.zig");

const usage = "usage: timeout [-g] [-v] [-k grace] [-s signal] [--preserve-status] duration command [args...]\n" ++
    "Durations accept ms, s, m or h. The default unit is seconds. Zero disables the deadline.\n" ++
    "The default signal is TERM. Surviving targets receive KILL after the grace period (default 1s).\n" ++
    "Use -g or --group to supervise a new process group. The default target is the direct child.\n";

fn arm(fd: i32, ns: u64) !void {
    const spec = p.ItimerSpec{ .value = .{
        .tv_sec = @intCast(ns / std.time.ns_per_s),
        .tv_nsec = @intCast(ns % std.time.ns_per_s),
    } };
    if (api.timerfdSettime(fd, 0, &spec, null) != 0) return error.Timer;
}

const Target = struct {
    pid: u32,
    group: bool,
    verbose: bool,
    status: ?u8 = null,
    timed_out: bool = false,
    escalating: bool = false,

    fn send(self: *const Target, sig: u32) !void {
        if (self.verbose) io.eprint("timeout: sending signal {d} to {s} {d}\n", .{ sig, if (self.group) @as([]const u8, "group") else "pid", self.pid });
        if (self.group) {
            const rc = api.killpg(self.pid, sig);
            if (rc < 0 and rc != p.negErrno(.ESRCH)) return error.Signal;
            // A command can move itself into another group after exec.
            // Still bound the direct child without signaling its new peers.
            if (self.status != null or api.getpgid(self.pid) == self.pid) return;
        }
        const rc = api.kill(self.pid, sig);
        if (rc < 0 and rc != p.negErrno(.ESRCH)) return error.Signal;
    }

    fn completed(self: *Target, preserve: bool) !?u8 {
        if (self.status == null) {
            var status: i32 = 0;
            const result = api.wait4(@intCast(self.pid), &status, p.WNOHANG);
            if (result == 0 or result == p.negErrno(.EINTR)) return null;
            if (result != self.pid) return error.Wait;
            self.status = cater.command.statusCode(status);
        }
        // A leader can exit on TERM while its workers ignore it. Keep
        // the already armed grace timer until the group drains or expires.
        if (self.group and self.escalating and api.killpg(self.pid, 0) == 0) return null;
        return if (self.timed_out and !preserve) 124 else self.status.?;
    }

    fn expire(self: *Target, cfg: options.Options, timer: i32) !void {
        if (!self.timed_out) {
            self.timed_out = true;
            try self.send(cfg.signal);
            if (cfg.signal == p.SIGKILL) return;
            if (cfg.grace != 0) {
                self.escalating = true;
                return arm(timer, cfg.grace);
            }
        }
        self.escalating = false;
        try self.send(p.SIGKILL);
    }
};

fn monitor(cfg: options.Options, pid: u32, signals: i32, timer: i32) !u8 {
    var target = Target{ .pid = pid, .group = cfg.group, .verbose = cfg.verbose };
    errdefer {
        target.send(p.SIGKILL) catch {};
        if (target.status == null) {
            _ = api.kill(pid, p.SIGKILL);
            while (api.wait4(@intCast(pid), null, 0) == p.negErrno(.EINTR)) {}
        }
    }
    // Both sides close the fork/exec race. EACCES means the child has
    // already entered its image after setting its own group.
    if (cfg.group) {
        const rc = api.setpgid(pid, pid);
        if (rc != 0 and rc != p.negErrno(.EACCES) and rc != p.negErrno(.ESRCH)) return error.Group;
    }
    try arm(timer, cfg.duration);
    const limit: usize = @intCast(@max(signals, timer) + 1);
    while (true) {
        if (try target.completed(cfg.preserve)) |code| return code;
        var ready = p.FdSet{};
        ready.insert(@intCast(signals));
        ready.insert(@intCast(timer));
        const n = api.pselect(limit, &ready, null, null, null, null);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.Select;
        // If exit and expiration are observed together, prefer the status
        // already published by the child over sending a late signal.
        if (try target.completed(cfg.preserve)) |code| return code;
        if (ready.contains(@intCast(signals))) {
            var records: [4]p.SignalFdInfo = undefined;
            const count = cater.events.readSignals(signals, &records);
            if (count < 0 and count != p.negErrno(.EAGAIN)) return error.ReadSignal;
            if (count > 0) {
                for (records[0..@intCast(count)]) |r| {
                    if (r.signo != p.SIGCHLD) try target.send(r.signo);
                }
            }
        }
        if (!ready.contains(@intCast(timer))) continue;
        var ticks: u64 = 0;
        if (cater.events.read(timer, &ticks) != 0 or ticks == 0) return error.ReadTimer;
        try target.expire(cfg, timer);
    }
}

fn run(cfg: options.Options, args: []const [:0]const u8, env: cater.command.Environment) !u8 {
    const mask = p.signalBit(p.SIGCHLD) | p.signalBit(p.SIGHUP) | p.signalBit(p.SIGINT) | p.signalBit(p.SIGTERM);
    var old: u64 = 0;
    if (api.sigprocmask(p.SIG_BLOCK, &mask, &old) != 0) return error.Block;
    // An inherited SIG_IGN for SIGCHLD would cause automatic reaping.
    var previous: p.SigAction = .{};
    if (api.sigaction(p.SIGCHLD, &.{ .flags = p.SA_NOCLDSTOP }, &previous) != 0) return error.Disposition;
    const signals: i32 = @intCast(api.signalfd(-1, &mask, p.O_CLOEXEC | p.O_NONBLOCK));
    if (signals < 0) return error.OpenSignals;
    defer _ = api.close(signals);
    const timer: i32 = @intCast(api.timerfdCreate(p.CLOCK_MONOTONIC, p.O_CLOEXEC | p.O_NONBLOCK));
    if (timer < 0) return error.OpenTimer;
    defer _ = api.close(timer);
    const pid = api.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        if (cfg.group and api.setpgid(0, 0) != 0) api.exitGroup(125);
        if (api.sigaction(p.SIGCHLD, &previous, null) != 0 or api.sigprocmask(p.SIG_SETMASK, &old, null) != 0)
            api.exitGroup(125);
        const failure = cater.command.exec(args, env);
        io.eprint("timeout: cannot run {s} ({d})\n", .{ args[0], failure });
        api.exitGroup(if (failure == p.negErrno(.ENOENT)) 127 else 126);
    }
    return monitor(cfg, @intCast(pid), signals, timer);
}

/// Run one command with a monotonic deadline and optional kill grace.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const cfg = options.parse(args) catch {
        io.writeAll(2, usage);
        return 125;
    };
    return run(cfg, args[cfg.command..], env) catch |err| {
        io.eprint("timeout: {s}\n", .{@errorName(err)});
        return 125;
    };
}
