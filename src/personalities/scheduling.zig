//! Layer 4 Linux scheduling calls. Validate versioned records and finish
//! usercopy before entering the process layer. The scheduler never observes
//! a partial request or a pointer into the calling address space.

const std = @import("std");
const p = @import("../abi/posix.zig");
const proc = @import("../subsystems/proc/process.zig");
const policy = proc.scheduling;
const time = @import("../ke/time.zig");
const copy = @import("../mm/usercopy.zig");
const common = @import("posix_common.zig");
const Attr = p.SchedAttr;
const max_record = 4096;
const zeros: [max_record]u8 = @splat(0);

fn badSize(owner: *proc.Process, address: u64) error{BadSize} {
    const size: u32 = @sizeOf(Attr);
    copy.writeUserValue(u32, owner.image.space, address, &size) catch {};
    return error.BadSize;
}

fn readChange(owner: *proc.Process, address: u64) !policy.Change {
    const space = owner.image.space;
    const supplied = try copy.readUserValue(u32, space, address);
    const size = if (supplied == 0) p.sched_attr_min else supplied;
    if (size < p.sched_attr_min or size > max_record) return badSize(owner, address);
    var attr = Attr{};
    const bytes = std.mem.asBytes(&attr);
    try copy.copyFromUser(space, bytes[0..@min(bytes.len, size)], address);
    if (size > bytes.len) {
        const tail = (try owner.ioBuffer())[0 .. size - bytes.len];
        try copy.copyFromUser(space, tail, address + bytes.len);
        for (tail) |b| if (b != 0) return badSize(owner, address);
    }

    const flags = attr.sched_flags;
    const supported = p.SCHED_FLAG_RESET_ON_FORK | p.SCHED_FLAG_KEEP_POLICY | p.SCHED_FLAG_KEEP_PARAMS;
    if (flags & ~supported != 0 or attr.sched_policy > std.math.maxInt(i32)) return error.InvalidArgument;
    const keep = flags & p.SCHED_FLAG_KEEP_PARAMS != 0;
    const selected = flags & p.SCHED_FLAG_KEEP_POLICY == 0;
    if (selected and attr.sched_policy == p.SCHED_DEADLINE) {
        if (attr.sched_priority != 0 or attr.sched_runtime < 1024 or attr.sched_deadline < attr.sched_runtime or
            (attr.sched_period != 0 and attr.sched_period < attr.sched_deadline)) return error.InvalidArgument;
        return error.Privileged;
    }
    if (!keep and (attr.sched_runtime != 0 or attr.sched_period != 0 or attr.sched_deadline != 0)) return error.CustomSlice;
    return .{
        .policy = if (selected) attr.sched_policy else null,
        .priority = if (keep) 0 else attr.sched_priority,
        .nice = if (keep) null else attr.sched_nice,
        .reset = flags & p.SCHED_FLAG_RESET_ON_FORK != 0,
    };
}

fn run(owner: *proc.Process, nr: u64, args: [6]u64) !i64 {
    const space = owner.image.space;
    const id: u32 = @truncate(args[0]);
    const word: u32 = @truncate(args[1]);
    switch (nr) {
        p.Sys.sched_get_priority_max, p.Sys.sched_get_priority_min => return try policy.range(id, nr == p.Sys.sched_get_priority_max),
        p.Sys.getpriority => {
            const nice = try policy.priority(id, word, null);
            return 20 - @as(i64, nice);
        },
        p.Sys.setpriority => {
            _ = try policy.priority(id, word, @bitCast(@as(u32, @truncate(args[2]))));
            return 0;
        },
        else => {},
    }

    if (id > std.math.maxInt(i32)) return error.InvalidArgument;
    switch (nr) {
        p.Sys.sched_setscheduler, p.Sys.sched_setparam => {
            const setting = nr == p.Sys.sched_setscheduler;
            const address = if (setting) args[2] else args[1];
            if (address == 0) return error.InvalidArgument;
            const param = try copy.readUserValue(p.SchedParam, space, address);
            var change = policy.Change{ .priority = @bitCast(param.sched_priority) };
            if (setting) {
                change.policy = word & ~p.SCHED_RESET_ON_FORK;
                change.reset = word & p.SCHED_RESET_ON_FORK != 0;
                if (change.policy.? == p.SCHED_DEADLINE) return error.InvalidArgument;
            }
            _ = try policy.policyFor(id, change);
        },
        p.Sys.sched_getscheduler => {
            const cfg = try policy.policyFor(id, null);
            const flag: u32 = if (cfg.reset_on_fork) p.SCHED_RESET_ON_FORK else 0;
            return policy.number(cfg.class) | flag;
        },
        p.Sys.sched_getparam => {
            if (args[1] == 0) return error.InvalidArgument;
            _ = try policy.policyFor(id, null);
            try copy.writeUserValue(p.SchedParam, space, args[1], &.{});
        },
        p.Sys.sched_rr_get_interval => {
            const cfg = try policy.policyFor(id, null);
            const ns = @as(u64, cfg.ticks()) * 1_000_000_000 / time.tick_hz;
            try copy.writeUserValue(p.Timespec, space, args[1], &.{
                .tv_sec = @intCast(ns / 1_000_000_000),
                .tv_nsec = @intCast(ns % 1_000_000_000),
            });
        },
        p.Sys.sched_setattr => {
            if (args[1] == 0 or @as(u32, @truncate(args[2])) != 0) return error.InvalidArgument;
            _ = try policy.policyFor(id, try readChange(owner, args[1]));
        },
        p.Sys.sched_getattr => {
            const size: u32 = @truncate(args[2]);
            if (args[1] == 0 or @as(u32, @truncate(args[3])) != 0 or size < p.sched_attr_min or size > max_record)
                return error.InvalidArgument;
            const cfg = try policy.policyFor(id, null);
            const attr = Attr{
                .size = @min(size, @sizeOf(Attr)),
                .sched_policy = policy.number(cfg.class),
                .sched_nice = cfg.nice,
                .sched_flags = if (cfg.reset_on_fork) p.SCHED_FLAG_RESET_ON_FORK else 0,
                .sched_util_max = 1024,
            };
            try copy.copyToUser(space, args[1], std.mem.asBytes(&attr)[0..attr.size]);
            if (size > attr.size) {
                try copy.copyToUser(space, args[1] + attr.size, zeros[0 .. size - attr.size]);
            }
        },
        else => unreachable,
    }
    return 0;
}

/// Dispatch priority selectors and per-thread scheduler operations.
pub noinline fn dispatch(owner: *proc.Process, nr: u64, args: [6]u64) i64 {
    return run(owner, nr, args) catch |err| switch (err) {
        error.Privileged => p.negErrno(.EPERM),
        error.CustomSlice => p.negErrno(.EOPNOTSUPP),
        error.BadSize => p.negErrno(.E2BIG),
        else => common.mapError(err),
    };
}
