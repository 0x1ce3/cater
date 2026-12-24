//! Userspace command timer. Stay in the terminal's process group, let the
//! command handle terminal signals and collect its final wait record once.

const std = @import("std");
const cater = @import("cater");
const io = cater.io;
const api = cater.posix;
const p = cater.abi.posix;

const usage = "usage: time [-p|-v] [--] command [args...]\n";

fn now() !u64 {
    var ts: p.Timespec = undefined;
    if (api.clockGettime(p.CLOCK_MONOTONIC, &ts) != 0) return error.Clock;
    return ts.waitMicros();
}

fn seconds(label: []const u8, us: u64) void {
    io.eprint("{s} {d}.{d:0>6}\n", .{ label, us / 1_000_000, us % 1_000_000 });
}

fn report(elapsed: u64, result: p.Rusage, code: u8, verbose: bool) !void {
    const user = try result.ru_utime.toMicros();
    const system = try result.ru_stime.toMicros();
    seconds("real", elapsed);
    seconds("user", user);
    seconds("sys", system);
    if (verbose) {
        const percent = ((user +| system) *| 100) / @max(1, elapsed);
        io.eprint("CPU {d}%\npeak RSS {d} KiB\nfaults {d} minor, {d} major\nswitches {d} voluntary, {d} involuntary\nexit {d}\n", .{
            percent, result.ru_maxrss, result.ru_minflt, result.ru_majflt, result.ru_nvcsw, result.ru_nivcsw, code,
        });
    }
}

fn collect(child: u32, result: *p.Rusage) !i32 {
    errdefer {
        _ = api.kill(child, p.SIGKILL);
        while (api.wait4(@intCast(child), null, 0) == p.negErrno(.EINTR)) {}
    }
    while (true) {
        var status: i32 = undefined;
        const n = api.wait4Usage(@intCast(child), &status, p.WUNTRACED, result);
        if (n == p.negErrno(.EINTR)) continue;
        if (n != child) return error.Wait;
        if (status & 0xff != 0x7f) return status;
        // Reflect a command stop to the shell. A foreground group resume
        // already continued the child. A PID-only resume needs forwarding.
        if (api.kill(@intCast(api.getpid()), p.SIGSTOP) != 0) return error.Stop;
        if (api.wait4(@intCast(child), null, p.WCONTINUED | p.WNOHANG) == 0)
            _ = api.kill(child, p.SIGCONT);
    }
}

fn run(args: []const [:0]const u8, env: cater.command.Environment, verbose: bool) !u8 {
    const blocked = p.signalBit(p.SIGINT) | p.signalBit(p.SIGQUIT) | p.signalBit(p.SIGTSTP) | p.signalBit(p.SIGTTIN) | p.signalBit(p.SIGTTOU);
    var old: u64 = 0;
    var action: p.SigAction = undefined;
    if (api.sigprocmask(p.SIG_BLOCK, &blocked, &old) != 0 or api.sigaction(p.SIGCHLD, &.{}, &action) != 0)
        return error.Signals;
    var modes: p.tty.Termios = undefined;
    const terminal = api.tcgetattr(0, &modes) == 0;
    const start = try now();
    const pid = api.fork();
    if (pid < 0) return error.Fork;
    if (pid == 0) {
        if (api.sigaction(p.SIGCHLD, &action, null) != 0 or api.sigprocmask(p.SIG_SETMASK, &old, null) != 0)
            api.exitGroup(125);
        const rc = cater.command.exec(args, env);
        io.eprint("time: cannot run {s} ({d})\n", .{ args[0], rc });
        api.exitGroup(if (rc == p.negErrno(.ENOENT)) 127 else 126);
    }
    var record: p.Rusage = undefined;
    const status = try collect(@intCast(pid), &record);
    if (terminal and status & 127 != 0 and api.tcgetpgrp(0) == api.getpgid(0))
        _ = api.tcsetattr(0, p.tty.TCSETS, &modes);
    const code = cater.command.statusCode(status);
    try report((try now()) -| start, record, code, verbose);
    return code;
}

/// Print elapsed and CPU seconds on stderr while preserving command output.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage ++ "Use -v for CPU percentage, peak memory, faults, switches and exit status.\n");
        return 0;
    }
    const verbose = args.len > 1 and std.mem.eql(u8, args[1], "-v");
    var i: usize = if (verbose or (args.len > 1 and std.mem.eql(u8, args[1], "-p"))) 2 else 1;
    if (i < args.len and std.mem.eql(u8, args[i], "--")) {
        i += 1;
    } else if (i < args.len and std.mem.startsWith(u8, args[i], "-")) {
        io.writeAll(2, usage);
        return 2;
    }
    if (i == args.len) {
        io.writeAll(2, usage);
        return 2;
    }
    return run(args[i..], env, verbose) catch |err| {
        io.eprint("time: {s}\n", .{@errorName(err)});
        return 125;
    };
}
