//! Userspace resource limit inspector and command launcher. Parse every
//! option before changing the launcher's own limits. Other PIDs are read-only.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const syntax = @import("limit_args.zig");
const decimal = @import("signal_arg.zig").decimal;
const eql = std.mem.eql;

const usage =
    "usage: prlimit [-p PID] [--resource ...]\n" ++
    "       prlimit [--resource=soft:hard ...] [--] command [args...]\n" ++
    "Set cpu (seconds), nofile, nproc, sigpending, fsize, as, data, stack or nice.\n" ++
    "The nice ceiling is 20 minus the soft value. The hard limit starts at 20.\n" ++
    "File and memory limits are in bytes. Stack changes apply at exec.\n" ++
    "A single number sets both limits. An empty half keeps its old value.\n" ++
    "Use unlimited for an unbounded value. Run without arguments to list limits.\n";

// Indexed by the Linux resource number.
const names = [p.RLIM_NLIMITS][]const u8{
    "cpu",     "fsize", "data",  "stack",      "core",     "rss",  "nproc",  "nofile",
    "memlock", "as",    "locks", "sigpending", "msgqueue", "nice", "rtprio", "rttime",
};

fn key(name: []const u8) !usize {
    for (names, 0..) |n, i| {
        if (eql(u8, n, name)) return i;
    }
    return error.Usage;
}

const Plan = struct {
    pid: ?i32 = null,
    selected: [names.len]bool = @splat(false),
    changes: [names.len]?syntax.Pair = @splat(null),
    command: usize = 0,
};

fn parse(args: []const [:0]const u8) !Plan {
    var result = Plan{};
    var changing = false;
    var selecting = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(u8, arg, "--")) {
            i += 1;
            if (i == args.len) return error.Usage;
            break;
        }
        if (eql(u8, arg, "-p") or eql(u8, arg, "--pid")) {
            i += 1;
            if (i >= args.len or result.pid != null) return error.Usage;
            const pid = try decimal(args[i]);
            if (pid > std.math.maxInt(i32)) return error.Usage;
            result.pid = @intCast(pid);
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "-")) break;
        if (!std.mem.startsWith(u8, arg, "--")) return error.Usage;
        const end = std.mem.indexOfScalar(u8, arg, '=') orelse arg.len;
        const id = try key(arg[2..end]);
        if (result.selected[id]) return error.Usage;
        result.selected[id] = true;
        if (end < arg.len) {
            result.changes[id] = try syntax.pair(arg[end + 1 ..]);
            changing = true;
        } else selecting = true;
    }
    if (i < args.len) {
        if (selecting or result.pid != null) return error.Usage;
    } else {
        if (changing) return error.Usage;
        if (!selecting) result.selected = @splat(true);
    }
    result.command = i;
    return result;
}

fn show(n: u64) void {
    if (n == p.RLIM_INFINITY) io.writeAll(1, "unlimited") else io.print("{d}", .{n});
}

fn problem(id: usize, rc: i64) u8 {
    const reason: []const u8 = if (rc == p.negErrno(.EPERM)) "cannot raise the hard limit" else if (rc == p.negErrno(.EINVAL)) "soft limit exceeds hard limit" else if (rc == p.negErrno(.ESRCH)) "process not found" else if (rc == p.negErrno(.EOPNOTSUPP)) "fixed limit" else "operation failed";
    io.eprint("prlimit: {s}: {s} ({d})\n", .{ names[id], reason, rc });
    return 1;
}

/// Print a snapshot or exec one command with inherited resource limits.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    const launch = plan.command < args.len;
    var values: [names.len]p.Rlimit = undefined;
    for (plan.selected, 0..) |chosen, i| {
        if (!chosen) continue;
        const rc = api.prlimit(plan.pid orelse 0, @intCast(i), null, &values[i]);
        if (rc < 0) return problem(i, rc);
        if (plan.changes[i]) |change| {
            const old = values[i];
            values[i] = .{ .rlim_cur = change.soft orelse old.rlim_cur, .rlim_max = change.hard orelse old.rlim_max };
            if (values[i].rlim_cur > values[i].rlim_max) return problem(i, p.negErrno(.EINVAL));
            if (values[i].rlim_max > old.rlim_max) return problem(i, p.negErrno(.EPERM));
        }
    }
    for (plan.selected, 0..) |chosen, i| {
        if (!chosen) continue;
        const value = values[i];
        if (launch) {
            const rc = api.setrlimit(@intCast(i), &value);
            if (rc < 0) return problem(i, rc);
        } else {
            io.print("{s} ", .{names[i]});
            show(value.rlim_cur);
            io.writeAll(1, " ");
            show(value.rlim_max);
            io.writeAll(1, "\n");
        }
    }
    if (!launch) return 0;
    const cmd = args[plan.command..];
    const rc = cater.command.exec(cmd, env);
    const detail: []const u8 = if (rc == p.negErrno(.ENOMEM)) " insufficient memory" else if (rc == p.negErrno(.E2BIG)) " arguments or initial stack exceed limit" else "";
    io.eprint("prlimit: cannot run {s} ({d}){s}\n", .{ cmd[0], rc, detail });
    return if (rc == p.negErrno(.ENOENT)) 127 else 126;
}
