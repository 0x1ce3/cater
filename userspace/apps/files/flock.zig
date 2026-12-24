//! Userspace advisory lock launcher. The waiting parent keeps its file
//! description alive even when the child closes its copy during exec.
//! Timed waits use monotonic deadlines and bounded nonblocking retries.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const io = cater.io;
const command = cater.command;
const syntax = @import("lock_args.zig");

const usage =
    \\usage: flock [-s|-x|-u] [-n|-w duration] [-E code] [range] fd
    \\       flock [-s|-x] [-n|-w duration] [-E code] [-o|-F] [range] path command [args...]
    \\       flock [options] path -c 'script'
    \\range: [--fcntl] [--start offset] [--length bytes] selects OFD locking
    \\
;

fn open(plan: syntax.Plan) i64 {
    const flags: u32 = if (plan.close) p.O_CLOEXEC else 0;
    const path = plan.path.?;
    const mode: u32 = if (plan.ofd and plan.mode == .exclusive) p.O_RDWR else p.O_RDONLY;
    const fd = api.open(path, flags | mode | p.O_CREAT, 0o666);
    if (fd == p.negErrno(.EISDIR) and mode == p.O_RDONLY)
        return api.open(path, flags | p.O_RDONLY, 0);
    return fd;
}

fn attempt(fd: i32, plan: syntax.Plan, blocking: bool) i64 {
    if (plan.ofd) {
        var record = p.Flock{
            .l_type = switch (plan.mode) {
                .shared => p.F_RDLCK,
                .exclusive => p.F_WRLCK,
                .unlock => p.F_UNLCK,
            },
            .l_start = plan.start,
            .l_len = plan.length,
        };
        return api.recordLock(fd, if (blocking) p.F_OFD_SETLKW else p.F_OFD_SETLK, &record);
    }
    const operation: u32 = switch (plan.mode) {
        .shared => p.LOCK_SH,
        .exclusive => p.LOCK_EX,
        .unlock => p.LOCK_UN,
    };
    return api.flock(fd, if (blocking) operation else operation | p.LOCK_NB);
}

fn now() ?u64 {
    var ts: p.Timespec = undefined;
    if (api.clockGettime(p.CLOCK_MONOTONIC, &ts) != 0) return null;
    return ts.waitMicros() catch null;
}

fn acquire(fd: i32, plan: syntax.Plan) i64 {
    const ns = plan.timeout orelse return attempt(fd, plan, true);
    if (ns == 0) return attempt(fd, plan, false);
    const deadline = (now() orelse return p.negErrno(.EIO)) +| (ns / 1000 + @intFromBool(ns % 1000 != 0));
    while (true) {
        const result = attempt(fd, plan, false);
        if (result != p.negErrno(.EAGAIN) and result != p.negErrno(.EACCES)) return result;
        const remaining = deadline -| (now() orelse return p.negErrno(.EIO));
        if (remaining == 0) return result;
        const slept = api.nanosleep(&.{ .tv_nsec = syntax.retryNanos(remaining) });
        if (slept < 0 and slept != p.negErrno(.EINTR)) return slept;
        if ((now() orelse return p.negErrno(.EIO)) >= deadline) return result;
    }
}

fn launch(plan: syntax.Plan, args: []const [:0]const u8, env: command.Environment) u8 {
    const shell = [_][:0]const u8{ "/bin/sh", "-c", args[plan.command] };
    const child = if (plan.shell) &shell else args[plan.command..];
    const result = command.exec(child, env);
    io.eprint("flock: cannot run {s} ({d})\n", .{ child[0], result });
    return if (result == p.negErrno(.ENOENT)) 127 else 126;
}

/// Lock a borrowed descriptor or run a command with an open lock file.
pub fn main(args: []const [:0]const u8, env: command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = syntax.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    const fd: i32 = plan.fd orelse blk: {
        const result = open(plan);
        if (result < 0) {
            io.eprint("flock: cannot open {s} ({d})\n", .{ plan.path.?, result });
            return 1;
        }
        break :blk @intCast(result);
    };
    defer if (plan.path != null) {
        _ = api.close(fd);
    };
    const locked = acquire(fd, plan);
    if (locked == p.negErrno(.EAGAIN) or locked == p.negErrno(.EACCES)) return plan.conflict;
    if (locked < 0) {
        io.eprint("flock: lock failed on descriptor {d} ({d})\n", .{ fd, locked });
        return 1;
    }
    if (plan.fd != null) return 0;
    if (plan.no_fork) return launch(plan, args, env);

    var previous: p.SigAction = .{};
    if (api.sigaction(p.SIGCHLD, &.{}, &previous) != 0) return 1;
    const pid = api.fork();
    if (pid < 0) {
        io.eprint("flock: fork failed ({d})\n", .{pid});
        return 1;
    }
    if (pid == 0) {
        if (api.sigaction(p.SIGCHLD, &previous, null) != 0) api.exitGroup(1);
        api.exitGroup(launch(plan, args, env));
    }
    var status: i32 = undefined;
    while (true) {
        const waited = api.wait4(@intCast(pid), &status, 0);
        if (waited == p.negErrno(.EINTR)) continue;
        if (waited != pid) return 1;
        return command.statusCode(status);
    }
}
