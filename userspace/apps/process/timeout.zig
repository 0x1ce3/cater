//! Userspace deadline supervisor. Block signals before fork, restore them
//! in the child and consume them synchronously in the parent. Only the
//! parent owns the deadline and reaps its single direct child.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const options = @import("timeout_args.zig");

const usage = "usage: timeout [--cpu] [-g] [-v] [-k grace] [-s signal] [--preserve-status] duration command [args...]\n" ++
    "Durations accept ms, s, m or h. The default unit is seconds. Zero disables the deadline.\n" ++
    "The default signal is TERM. Surviving targets receive KILL after the grace period (default 1s).\n" ++
    "Use --cpu for the direct child's CPU time across threads. The grace period always uses elapsed time.\n" ++
    "Use -g or --group to supervise a new process group. The default target is the direct child.\n";

fn schedule(ns: u64) p.ItimerSpec {
    return .{ .value = .{
        .tv_sec = @intCast(ns / std.time.ns_per_s),
        .tv_nsec = @intCast(ns % std.time.ns_per_s),
    } };
}

fn arm(fd: i32, ns: u64) !void {
    if (api.timerfdSettime(fd, 0, &schedule(ns), null) != 0) return error.Timer;
}

// The supervisor owns the timer, so replacing the command's image does
// not discard its CPU limit. Only the direct child's clock is measured.
fn cpuTimer(pid: u32, ns: u64) !u32 {
    const clock = try p.usage.CpuClock.encode(pid, false);
    var id: u32 = undefined;
    if (api.timerCreate(clock, &.{ .signo = p.SIGRTMAX }, &id) != 0) return error.CpuClock;
    errdefer _ = api.timerDelete(id);
    if (api.timerSettime(id, 0, &schedule(ns), null) != 0) return error.CpuTimer;
    return id;
}

const Target = struct {
    pid: u32,
    group: bool,
    verbose: bool,
    status: ?u8 = null,
    timed_out: bool = false,
    escalating: bool = false,
    supervisor: u32 = 0,
    saved: p.tty.Termios = .{},

    fn giveTerminal(self: *const Target) !void {
        if (self.supervisor != 0 and api.tcgetpgrp(0) == self.supervisor and api.tcsetpgrp(0, self.pid) != 0)
            return error.Foreground;
    }

    fn reclaim(self: *const Target) void {
        if (self.supervisor != 0 and api.tcgetpgrp(0) == self.pid)
            _ = api.tcsetpgrp(0, self.supervisor);
    }

    // A group supervisor is the shell's waitable child. Reflect a stop
    // from the command group and hand it back the terminal only on fg.
    fn reflectStop(self: *const Target) !void {
        self.reclaim();
        if (api.kill(self.supervisor, p.SIGSTOP) != 0) return error.Stop;
        try self.giveTerminal();
        try self.send(p.SIGCONT);
    }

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
            const flags = if (self.supervisor != 0) p.WNOHANG | p.WUNTRACED else p.WNOHANG;
            const result = api.wait4(@intCast(self.pid), &status, flags);
            if (result == 0 or result == p.negErrno(.EINTR)) return null;
            if (result != self.pid) return error.Wait;
            if (status & 0xff == 0x7f) {
                try self.reflectStop();
                return null;
            }
            self.status = cater.command.statusCode(status);
            if (self.supervisor != 0 and status & 127 != 0) {
                self.reclaim();
                if (api.tcgetpgrp(0) == self.supervisor) _ = api.tcsetattr(0, p.tty.TCSETS, &self.saved);
            }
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

fn monitor(cfg: options.Options, pid: u32, signals: i32, timer: i32, gate: *cater.JobGate) !u8 {
    var target = Target{ .pid = pid, .group = cfg.group, .verbose = cfg.verbose };
    defer target.reclaim();
    errdefer {
        target.send(p.SIGKILL) catch {};
        if (target.status == null) {
            _ = api.kill(pid, p.SIGKILL);
            while (api.wait4(@intCast(pid), null, 0) == p.negErrno(.EINTR)) {}
        }
    }
    if (cfg.group) {
        if (api.setpgid(pid, pid) != 0) return error.Group;
        const own = api.getpid();
        if (api.getpgid(0) == own and api.tcgetpgrp(0) > 0) {
            if (api.tcgetattr(0, &target.saved) != 0) return error.Terminal;
            target.supervisor = @intCast(own);
            try target.giveTerminal();
        }
    }
    const cpu = if (cfg.cpu) try cpuTimer(pid, cfg.duration) else null;
    defer if (cpu) |id| {
        _ = api.timerDelete(id);
    };
    if (!cfg.cpu) try arm(timer, cfg.duration);
    gate.release();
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
                    if (r.signo == p.SIGRTMAX and r.code == p.SI_TIMER and cpu == r.tid) {
                        if (cfg.verbose) io.eprint("timeout: CPU budget exhausted for pid {d}\n", .{pid});
                        try target.expire(cfg, timer);
                    } else if (r.signo != p.SIGCHLD) try target.send(r.signo);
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
    var mask = p.signalBit(p.SIGCHLD) | p.signalBit(p.SIGHUP) | p.signalBit(p.SIGINT) | p.signalBit(p.SIGTERM);
    if (cfg.cpu) mask |= p.signalBit(p.SIGRTMAX);
    var old: u64 = 0;
    if (api.sigprocmask(p.SIG_BLOCK, &mask, &old) != 0) return error.Block;
    // An inherited SIG_IGN for SIGCHLD would cause automatic reaping.
    var previous: p.SigAction = .{};
    if (api.sigaction(p.SIGCHLD, &.{ .flags = if (cfg.group) 0 else p.SA_NOCLDSTOP }, &previous) != 0) return error.Disposition;
    const signals: i32 = @intCast(api.signalfd(-1, &mask, p.O_CLOEXEC | p.O_NONBLOCK));
    if (signals < 0) return error.OpenSignals;
    defer _ = api.close(signals);
    const timer: i32 = @intCast(api.timerfdCreate(p.CLOCK_MONOTONIC, p.O_CLOEXEC | p.O_NONBLOCK));
    if (timer < 0) return error.OpenTimer;
    defer _ = api.close(timer);
    var gate: cater.JobGate = .{};
    defer gate.release();
    if (cfg.group) {
        const no_stop = p.signalBit(p.SIGTTOU);
        if (api.sigprocmask(p.SIG_BLOCK, &no_stop, null) != 0) return error.Block;
    }
    if (cfg.group or cfg.cpu) try gate.open();
    const pid = api.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        if (cfg.group or cfg.cpu) gate.join(if (cfg.group) 0 else null) catch api.exitGroup(125);
        if (api.sigaction(p.SIGCHLD, &previous, null) != 0 or api.sigprocmask(p.SIG_SETMASK, &old, null) != 0)
            api.exitGroup(125);
        const failure = cater.command.exec(args, env);
        io.eprint("timeout: cannot run {s} ({d})\n", .{ args[0], failure });
        api.exitGroup(if (failure == p.negErrno(.ENOENT)) 127 else 126);
    }
    return monitor(cfg, @intCast(pid), signals, timer, &gate);
}

/// Run one command with an elapsed or CPU deadline and an elapsed grace.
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
