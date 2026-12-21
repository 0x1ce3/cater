//! Userspace terminal recorder. Fork one isolated controlling session,
//! keep recordings out of the child and restore its original signal mask.
//! Only bytes read from the PTY master enter the output transcript.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const io = cater.io;
const options = @import("recording.zig");
const relay = @import("terminal_relay.zig");
const Transcript = @import("transcript.zig").Transcript;

const usage = "usage: script [-aqef] [-t timing] [-c command] [output] [-- program args...]\n" ++
    "Run an interactive shell by default. Output defaults to /tmp/typescript.\n" ++
    "-a append, -q quiet, -e return command status, -f sync each output chunk.\n" ++
    "-t writes a separate classic timing file. Terminal echo appears in the recording.\n";

fn execute(cfg: options.Record, env: cater.command.Environment, mask: u64, previous: *const p.SigAction) noreturn {
    if (api.sigaction(p.SIGCHLD, previous, null) != 0 or api.sigprocmask(p.SIG_SETMASK, &mask, null) != 0)
        api.exitGroup(125);
    const shell = [_][:0]const u8{ "/bin/sh", "-c", cfg.shell orelse "" };
    const args = if (cfg.command.len != 0) cfg.command else shell[0..if (cfg.shell == null) @as(usize, 1) else 3];
    const failure = cater.command.exec(args, env);
    io.eprint("script: cannot run {s} ({d})\n", .{ args[0], failure });
    api.exitGroup(if (failure == p.negErrno(.ENOENT)) 127 else 126);
}

fn run(cfg: options.Record, env: cater.command.Environment) !u8 {
    const outer = try relay.Outer.init();
    var files = try Transcript.prepare(cfg);
    defer files.close();
    var old: u64 = 0;
    if (api.sigprocmask(p.SIG_BLOCK, &relay.mask, &old) != 0) return error.Mask;
    var previous: p.SigAction = .{};
    if (api.sigaction(p.SIGCHLD, &.{}, &previous) != 0) return error.Disposition;
    const signals: i32 = @intCast(api.signalfd(-1, &relay.mask, p.O_NONBLOCK | p.O_CLOEXEC));
    if (signals < 0) return error.SignalDescriptor;
    defer _ = api.close(signals);

    var master: i32 = undefined;
    const pid = cater.pty.fork(&master, &outer.modes, &outer.size);
    if (pid == 0) execute(cfg, env, old, &previous);
    if (pid < 0) return error.StartSession;
    var session = relay.Relay{
        .pid = @intCast(pid),
        .master = master,
        .signals = signals,
        .outer = outer,
        .files = &files,
        .flush = cfg.flush,
    };
    if (!cfg.quiet) io.eprint("Script started, output is {s}\n", .{cfg.output});
    const status = try session.run(cfg.append);
    if (!cfg.quiet) io.eprint("Script done, output is {s} (exit {d})\n", .{ cfg.output, status });
    return if (cfg.status) status else 0;
}

/// Launch a program or shell with its own PTY and output recording.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const cfg = options.recordArgs(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    return run(cfg, env) catch |err| {
        io.eprint("script: {s}\n", .{@errorName(err)});
        return 125;
    };
}
