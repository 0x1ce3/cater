//! Userspace CPU affinity utility. Validate masks before changing any
//! task. A command inherits the launcher's mask across exec. Group mode
//! uses one bounded thread snapshot and reports concurrent exits.

const std = @import("std");
const cater = @import("cater");
const io = cater.io;
const api = cater.posix;
const abi = cater.abi.native;
const p = cater.abi.posix;
const parse = @import("cpu_args.zig");

const usage =
    "usage: taskset [-c] MASK command [args...]\n" ++
    "       taskset -p [-ac] [MASK] TID\n" ++
    "Use hexadecimal masks or -c for CPU lists such as 0,2-4 or 0-6:2.\n" ++
    "Use -a with -p to select all threads of a PID. Zero selects self.\n";

const Plan = struct {
    all: bool = false,
    list: bool = false,
    target: ?u32 = null,
    mask: ?u64 = null,
    command: usize = 0,

    fn decode(self: Plan, value: []const u8) !u64 {
        return if (self.list) parse.list(value) else parse.hex(value);
    }
};

fn parseArgs(args: []const [:0]const u8) !Plan {
    var plan = Plan{};
    var pid = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "-")) break;
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len == 1) return error.Usage;
        for (arg[1..]) |ch| switch (ch) {
            'a' => plan.all = true,
            'c' => plan.list = true,
            'p' => pid = true,
            else => return error.Usage,
        };
    }
    const n = args.len - i;
    if (pid) {
        if (n == 0 or n > 2) return error.Usage;
        plan.target = try parse.task(args[args.len - 1]);
        if (n == 2) plan.mask = try plan.decode(args[i]);
    } else {
        if (plan.all or n < 2) return error.Usage;
        plan.mask = try plan.decode(args[i]);
        i += 1;
        if (std.mem.eql(u8, args[i], "--")) i += 1;
        if (i == args.len) return error.Usage;
        plan.command = i;
    }
    return plan;
}

fn problem(tid: u32, rc: i64) u8 {
    const reason: []const u8 = if (rc == p.negErrno(.EINVAL)) "no eligible CPU" else if (rc == p.negErrno(.ESRCH)) "task not found" else "affinity change failed";
    io.eprint("taskset: {d}: {s} ({d})\n", .{ tid, reason, rc });
    return 1;
}

fn display(tid: u32, label: []const u8, mask: u64, list: bool) void {
    io.print("pid {d} {s} affinity ", .{ tid, label });
    if (!list) {
        io.print("mask: {x}\n", .{mask});
        return;
    }
    io.writeAll(1, "list: ");
    var remaining = mask;
    while (remaining != 0) {
        const start: u32 = @ctz(remaining);
        var last = start;
        remaining &= remaining - 1;
        while (remaining != 0 and @ctz(remaining) == last + 1) {
            remaining &= remaining - 1;
            last += 1;
        }
        io.print("{d}", .{start});
        if (last != start) io.print("-{d}", .{last});
        if (remaining != 0) io.writeAll(1, ",");
    }
    io.writeAll(1, "\n");
}

fn operate(tid: u32, plan: Plan) u8 {
    var mask: u64 = 0;
    var rc = api.getAffinity(tid, &mask);
    if (rc < 0) return problem(tid, rc);
    display(tid, "current", mask, plan.list);
    if (plan.mask) |next| {
        rc = api.setAffinity(tid, next);
        if (rc < 0) return problem(tid, rc);
        rc = api.getAffinity(tid, &mask);
        if (rc < 0) return problem(tid, rc);
        display(tid, "new", mask, plan.list);
    }
    return 0;
}

noinline fn allThreads(pid: u32, plan: Plan) u8 {
    var rows: [abi.thread_capacity]abi.ThreadInfo = undefined;
    const count = cater.native.threads(pid, &rows);
    if (count < 0) return problem(pid, count);
    if (count == 0) return problem(pid, p.negErrno(.ESRCH));
    var failed: u8 = 0;
    for (rows[0..@intCast(count)]) |row| failed |= operate(row.tid, plan);
    return failed;
}

/// Query an existing task, change its mask, or launch a command in place.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = parseArgs(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    if (plan.target) |target| {
        if (plan.all) return allThreads(target, plan);
        return operate(if (target == 0) @intCast(api.gettid()) else target, plan);
    }
    const rc = api.setAffinity(0, plan.mask.?);
    if (rc < 0) return problem(@intCast(api.gettid()), rc);
    const cmd = args[plan.command..];
    const result = cater.command.exec(cmd, env);
    io.eprint("taskset: cannot run {s} ({d})\n", .{ cmd[0], result });
    return if (result == p.negErrno(.ENOENT)) 127 else 126;
}
