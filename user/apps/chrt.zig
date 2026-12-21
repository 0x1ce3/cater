//! Userspace scheduling policy control. All option parsing precedes the
//! first update. Group mode works from a bounded snapshot of live tasks.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const abi = cater.abi.native;
const io = cater.io;
const common = @import("sched_command.zig");
const syntax = @import("priority_args.zig");

const usage = "usage: chrt -m\n" ++
    "       chrt [-obifrR] priority command [args...]\n" ++
    "       chrt [-a] [-obifrR] -p [priority] TID\n" ++
    "Use -o normal, -b batch or -i idle with priority 0. FIFO (-f) and RR (-r, default) require permission.\n" ++
    "Use -R to reset privileged settings on fork, -a for all threads of a PID, -m for ranges.\n";

const Plan = struct {
    policy: ?u32 = null,
    priority: ?i32 = null,
    tid: ?u32 = null,
    all: bool = false,
    reset: bool = false,
    command: usize = 0,

    fn selected(self: Plan) u32 {
        const flag: u32 = if (self.reset) p.SCHED_RESET_ON_FORK else 0;
        return (self.policy orelse p.SCHED_RR) | flag;
    }

    fn parse(args: []const [:0]const u8) !Plan {
        var plan = Plan{};
        var pid = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const option = args[i];
            if (!std.mem.startsWith(u8, option, "-")) break;
            if (option.len == 1) return error.Usage;
            if (std.mem.eql(u8, option, "--")) {
                i += 1;
                break;
            }
            for (option[1..]) |ch| {
                const class: u32 = switch (ch) {
                    'o' => p.SCHED_OTHER,
                    'b' => p.SCHED_BATCH,
                    'i' => p.SCHED_IDLE,
                    'r' => p.SCHED_RR,
                    'f' => p.SCHED_FIFO,
                    'p' => {
                        pid = true;
                        continue;
                    },
                    'a' => {
                        plan.all = true;
                        continue;
                    },
                    'R' => {
                        plan.reset = true;
                        continue;
                    },
                    else => return error.Usage,
                };
                if (plan.policy != null) return error.Usage;
                plan.policy = class;
            }
        }
        if (pid) {
            const n = args.len - i;
            if (n < 1 or n > 2) return error.Usage;
            if (n == 1 and (plan.policy != null or plan.reset)) return error.Usage;
            plan.tid = try syntax.id(args[args.len - 1]);
            if (n == 2) plan.priority = @intCast(try syntax.id(args[i]));
        } else {
            if (plan.all or args.len - i < 2) return error.Usage;
            plan.priority = @intCast(try syntax.id(args[i]));
            i += 1;
            if (std.mem.eql(u8, args[i], "--")) i += 1;
            if (i == args.len) return error.Usage;
            plan.command = i;
        }
        return plan;
    }
};

fn ranges() u8 {
    for ([_]u32{ p.SCHED_OTHER, p.SCHED_BATCH, p.SCHED_IDLE, p.SCHED_FIFO, p.SCHED_RR }) |policy| {
        const low = api.schedPriorityMin(policy);
        const high = api.schedPriorityMax(policy);
        if (low < 0 or high < 0) return 1;
        io.print("SCHED_{s} {d}..{d}\n", .{ common.name(policy), low, high });
    }
    return 0;
}

fn show(tid: u32, label: []const u8) u8 {
    var attr = p.SchedAttr{};
    var slice = p.Timespec{};
    var rc = api.schedGetAttr(tid, &attr);
    if (rc == 0) rc = api.schedInterval(tid, &slice);
    if (rc < 0) return common.problem("chrt", tid, rc);
    const reset = attr.sched_flags & p.SCHED_FLAG_RESET_ON_FORK != 0;
    io.print("tid {d} {s} SCHED_{s}{s} priority {d} nice {d} slice {d} ms\n", .{
        tid,                 label,           common.name(attr.sched_policy),      if (reset) " RESET_ON_FORK" else "",
        attr.sched_priority, attr.sched_nice, @divTrunc(slice.tv_nsec, 1_000_000),
    });
    return 0;
}

fn operate(tid: u32, plan: Plan) u8 {
    if (show(tid, "current") != 0) return 1;
    const n = plan.priority orelse return 0;
    const rc = api.schedSetScheduler(tid, plan.selected(), &.{ .sched_priority = n });
    if (rc < 0) return common.problem("chrt", tid, rc);
    return show(tid, "new");
}

noinline fn group(pid: u32, plan: Plan) u8 {
    var rows: [abi.thread_capacity]abi.ThreadInfo = undefined;
    const n = cater.native.threads(pid, &rows);
    if (n <= 0) return common.problem("chrt", pid, if (n < 0) n else p.negErrno(.ESRCH));
    var failed: u8 = 0;
    for (rows[0..@intCast(n)]) |row| failed |= operate(row.tid, plan);
    return failed;
}

/// Inspect policy parameters or execute a new command under a chosen policy.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "-m")) return ranges();
    const plan = Plan.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    if (plan.tid) |id| {
        if (plan.all) return group(id, plan);
        return operate(if (id == 0) @intCast(api.gettid()) else id, plan);
    }
    const rc = api.schedSetScheduler(0, plan.selected(), &.{ .sched_priority = plan.priority.? });
    if (rc < 0) return common.problem("chrt", 0, rc);
    return common.launch("chrt", args[plan.command..], env);
}
