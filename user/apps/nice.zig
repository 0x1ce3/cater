//! Userspace nice utility. Only the launcher's own priority changes.
//! A failed adjustment leaves the requested program unexecuted.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const common = @import("sched_command.zig");
const syntax = @import("priority_args.zig");
const usage = "usage: nice [-n adjustment] [--] command [args...]\n" ++
    "Without a command, print the current nice value. Default adjustment is 10.\n";

/// Inspect the current priority or change it and exec a command in place.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    var before: i32 = 0;
    const rc = api.getPriority(p.PRIO_PROCESS, 0, &before);
    if (rc < 0) return common.problem("nice", 0, rc);
    if (args.len == 1) {
        cater.io.print("{d}\n", .{before});
        return 0;
    }
    const plan = syntax.Nice.parse(args) catch {
        cater.io.writeAll(2, usage);
        return 2;
    };
    const status = api.setPriority(p.PRIO_PROCESS, 0, before +| plan.increment);
    if (status < 0) return common.problem("nice", 0, status);
    return common.launch("nice", args[plan.command..], env);
}
