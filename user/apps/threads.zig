//! Interactive userspace thread diagnostic. Each worker owns its report.
//! The main thread prints results in creation order after joining them.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;

const Report = struct {
    gate: *u32,
    tid: i64 = 0,
    cpu: u32 = 0,
    affinity: u64 = 0,
};

fn worker(value: usize) usize {
    const report: *Report = @ptrFromInt(value);
    report.tid = api.gettid();
    if (api.getcpu(&report.cpu) != 0 or api.getAffinity(0, &report.affinity) != 8) return 1;
    while (@atomicLoad(u32, report.gate, .acquire) == 0) {
        const rc = api.futexWait(report.gate, 0, null);
        if (rc < 0 and rc != cater.abi.posix.negErrno(.EAGAIN) and rc != cater.abi.posix.negErrno(.EINTR)) return 1;
    }
    return 0;
}

fn usage() u8 {
    cater.io.eprint("Usage: threads [1-16]\n", .{});
    return 2;
}

/// Launch a bounded group and report actual scheduler assignments.
pub fn main(args: []const [:0]const u8) u8 {
    const count = switch (args.len) {
        1 => 4,
        2 => std.fmt.parseInt(usize, args[1], 10) catch return usage(),
        else => return usage(),
    };
    if (count == 0 or count > 16) return usage();
    var group: [16]cater.Thread = @splat(.{});
    var reports: [16]Report = undefined;
    var gate: u32 = 0;
    var started: usize = 0;
    for (0..count) |i| {
        reports[i] = .{ .gate = &gate };
        group[i].start(worker, @intFromPtr(&reports[i])) catch |err| {
            cater.io.eprint("threads: start failed ({s})\n", .{@errorName(err)});
            break;
        };
        started += 1;
    }
    @atomicStore(u32, &gate, 1, .release);
    _ = api.futexWake(&gate, @intCast(started));
    var mask: u64 = 0;
    cater.io.print("PID {d}\nTID     CPU   AFFINITY\n", .{api.getpid()});
    for (0..started) |i| {
        const tid = group[i].id;
        const rc = group[i].join() catch |err| {
            cater.io.eprint("threads: join failed ({s})\n", .{@errorName(err)});
            return 1;
        };
        const r = reports[i];
        if (rc != 0 or r.tid != tid or r.cpu >= 64 or r.affinity & (@as(u64, 1) << @intCast(r.cpu)) == 0) {
            cater.io.eprint("threads: inconsistent task information\n", .{});
            return 1;
        }
        mask |= @as(u64, 1) << @intCast(r.cpu);
        cater.io.print("{d:<8}{d:<6}0x{x}\n", .{ tid, r.cpu, r.affinity });
    }
    cater.io.print("Joined {d} worker{s} on {d} CPU{s}\n", .{ started, if (started == 1) "" else "s", @popCount(mask), if (@popCount(mask) == 1) "" else "s" });
    return if (started == count) 0 else 1;
}
