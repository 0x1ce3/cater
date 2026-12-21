//! Userspace renice. Validate every target before changing the first.
//! Report the effective priority after each individual update.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const io = cater.io;
const syntax = @import("priority_args.zig");
const common = @import("sched_command.zig");
const eql = std.mem.eql;

const usage = "usage: renice [-n] priority [-p|-g|-u] ID...\n" ++
    "Set an absolute nice value for thread IDs, process groups or user IDs.\n";

fn invalid() u8 {
    io.writeAll(2, usage);
    return 2;
}

fn change(which: u32, id: u32, priority: i32) u8 {
    var before: i32 = 0;
    var after: i32 = 0;
    var rc = api.getPriority(which, id, &before);
    if (rc == 0) rc = api.setPriority(which, id, priority);
    if (rc == 0) rc = api.getPriority(which, id, &after);
    if (rc < 0) return common.problem("renice", id, rc);
    io.print("{d}: old priority {d}, new priority {d}\n", .{ id, before, after });
    return 0;
}

/// Apply one priority to each target, reporting independent failures.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    var words = args[1..];
    if (words.len != 0 and eql(u8, words[0], "-n")) words = words[1..];
    if (words.len < 2) return invalid();
    const priority = syntax.value(words[0]) catch return invalid();
    words = words[1..];
    const selector = words[0];
    var which = p.PRIO_PROCESS;
    if (eql(u8, selector, "-g") or eql(u8, selector, "-u") or eql(u8, selector, "-p")) {
        if (eql(u8, selector, "-g")) which = p.PRIO_PGRP;
        if (eql(u8, selector, "-u")) which = p.PRIO_USER;
        words = words[1..];
    }
    if (words.len == 0) return invalid();
    for (words) |word| _ = syntax.id(word) catch return invalid();
    var failed: u8 = 0;
    for (words) |word| failed |= change(which, syntax.id(word) catch unreachable, priority);
    return failed;
}
