//! Userspace session launcher. Fork when a group leader must shed its
//! identity, or on request. The waiting parent owns exactly one child.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const io = cater.io;

const usage = "usage: setsid [-f] [-w] [--] command [args...]\n";

fn launch(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    const sid = api.setsid();
    if (sid < 0) {
        io.eprint("setsid: cannot start session ({d})\n", .{sid});
        return 1;
    }
    const result = cater.command.exec(args, env);
    io.eprint("setsid: cannot run {s} ({d})\n", .{ args[0], result });
    return if (result == p.negErrno(.ENOENT)) 127 else 126;
}

/// Start an isolated session and optionally wait for the command to finish.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    var always_fork = false;
    var wait = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--fork")) {
            always_fork = true;
        } else if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--wait")) {
            wait = true;
        } else if (std.mem.eql(u8, arg, "--help")) {
            io.writeAll(1, usage ++ "-f always forks. -w waits for a forked command and returns its status.\n");
            return 0;
        } else if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            io.writeAll(2, usage);
            return 2;
        } else break;
    }
    if (index == args.len) {
        io.writeAll(2, usage);
        return 2;
    }
    if (!always_fork and api.getpgid(0) != api.getpid()) return launch(args[index..], env);
    var previous: p.SigAction = .{};
    if (wait and api.sigaction(p.SIGCHLD, &.{}, &previous) != 0) return 1;
    const pid = api.fork();
    if (pid < 0) {
        io.eprint("setsid: fork failed ({d})\n", .{pid});
        return 1;
    }
    if (pid == 0) {
        if (wait and api.sigaction(p.SIGCHLD, &previous, null) != 0) api.exitGroup(1);
        api.exitGroup(launch(args[index..], env));
    }
    if (!wait) return 0;
    var status: i32 = 0;
    while (true) {
        const result = api.wait4(@intCast(pid), &status, 0);
        if (result == p.negErrno(.EINTR)) continue;
        if (result != pid) return 1;
        return cater.command.statusCode(status);
    }
}
