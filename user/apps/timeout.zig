//! Userspace deadline supervisor. Block signals before fork, restore them
//! in the child and consume them synchronously in the parent. Only the
//! parent owns the deadline and reaps its single direct child.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const options = @import("timeout_args.zig");

const usage = "usage: timeout [-v] [-k grace] [-s signal] [--preserve-status] duration command [args...]\n" ++
    "Durations accept ms, s, m or h. The default unit is seconds. Zero disables the deadline.\n" ++
    "The default signal is TERM. A direct child still running after the grace period (default 1s) receives KILL.\n";

fn arm(fd: i32, ns: u64) !void {
    const spec = p.ItimerSpec{ .value = .{
        .tv_sec = @intCast(ns / std.time.ns_per_s),
        .tv_nsec = @intCast(ns % std.time.ns_per_s),
    } };
    if (api.timerfdSettime(fd, 0, &spec, null) != 0) return error.Timer;
}

fn send(pid: u32, sig: u32, verbose: bool) !void {
    if (verbose) io.eprint("timeout: sending signal {d} to pid {d}\n", .{ sig, pid });
    const rc = api.kill(pid, sig);
    if (rc < 0 and rc != p.negErrno(.ESRCH)) return error.Signal;
}

fn statusCode(status: i32) u8 {
    const sig = status & 127;
    return @intCast(if (sig == 0) (status >> 8) & 255 else 128 + sig);
}

fn reap(pid: u32) !?u8 {
    var status: i32 = 0;
    const result = api.wait4(@intCast(pid), &status, p.WNOHANG);
    if (result == 0 or result == p.negErrno(.EINTR)) return null;
    if (result != pid) return error.Wait;
    return statusCode(status);
}

fn monitor(cfg: options.Options, pid: u32, signals: i32, timer: i32) !u8 {
    // No failure in the monitoring path may leave a running child behind.
    errdefer {
        _ = api.kill(pid, p.SIGKILL);
        while (api.wait4(@intCast(pid), null, 0) == p.negErrno(.EINTR)) {}
    }
    try arm(timer, cfg.duration);
    const limit: usize = @intCast(@max(signals, timer) + 1);
    var timed_out = false;
    var stopping = false;
    while (true) {
        if (try reap(pid)) |code| return if (timed_out and !cfg.preserve) 124 else code;
        var ready = p.FdSet{};
        ready.insert(@intCast(signals));
        ready.insert(@intCast(timer));
        const n = api.pselect(limit, &ready, null, null, null, null);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.Select;
        // If exit and expiration are observed together, prefer the status
        // already published by the child over sending a late signal.
        if (try reap(pid)) |code| return if (timed_out and !cfg.preserve) 124 else code;
        if (ready.contains(@intCast(signals))) {
            var records: [4]p.SignalFdInfo = undefined;
            const count = cater.events.readSignals(signals, &records);
            if (count < 0 and count != p.negErrno(.EAGAIN)) return error.ReadSignal;
            if (count > 0) {
                for (records[0..@intCast(count)]) |r| {
                    if (r.signo != p.SIGCHLD) try send(pid, r.signo, cfg.verbose);
                }
            }
        }
        if (!ready.contains(@intCast(timer))) continue;
        var ticks: u64 = 0;
        if (cater.events.read(timer, &ticks) != 0 or ticks == 0) return error.ReadTimer;
        timed_out = true;
        if (stopping or cfg.signal == p.SIGKILL) {
            try send(pid, p.SIGKILL, cfg.verbose);
        } else {
            try send(pid, cfg.signal, cfg.verbose);
            stopping = true;
            if (cfg.grace == 0) {
                try send(pid, p.SIGKILL, cfg.verbose);
            } else try arm(timer, cfg.grace);
        }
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
