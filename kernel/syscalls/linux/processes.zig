//! Layer 4 Linux process control, accounting and clocks. Decode signed IDs at
//! the ABI boundary. The executive returns copied values and releases its
//! lifecycle lock before any access to caller memory.

const abi = @import("cater_abi").posix;
const proc = @import("../../process/process.zig");
const copy = @import("../../memory/usercopy.zig");
const Request = proc.children.Request;
const time = @import("../../core/time.zig");

fn signed(raw: u64) i32 {
    return @truncate(@as(i64, @bitCast(raw)));
}

fn clock(p: *proc.Process, nr: u64, id: u32, address: u64) !i64 {
    const us = switch (id) {
        abi.CLOCK_REALTIME => time.realtimeUs(),
        abi.CLOCK_MONOTONIC, abi.CLOCK_BOOTTIME => time.uptimeUs(),
        else => try proc.accounting.cpuMicros(p, try abi.usage.CpuClock.decode(id)),
    };
    const resolution = nr == abi.Sys.clock_getres;
    if (resolution and address == 0) return 0;
    const result = if (resolution) abi.Timespec{ .tv_nsec = 1000 } else abi.Timespec{
        .tv_sec = @intCast(us / 1_000_000),
        .tv_nsec = @intCast((us % 1_000_000) * 1000),
    };
    try copy.writeUserValue(abi.Timespec, p.image.space, address, &result);
    return 0;
}

fn writeUsage(p: *proc.Process, address: u64, result: proc.children.Result) !void {
    if (result.pid == 0 or address == 0) return;
    try copy.writeUserValue(abi.Rusage, p.image.space, address, &result.usage.record());
}

/// Query resource or group state, move a process or collect a child transition.
pub fn dispatch(p: *proc.Process, nr: u64, args: [6]u64) !i64 {
    const pid = signed(args[0]);
    switch (nr) {
        abi.Sys.clock_gettime, abi.Sys.clock_getres => return clock(p, nr, @truncate(args[0]), args[1]),
        abi.Sys.gettimeofday => {
            if (args[0] != 0) try copy.writeUserValue(abi.Timeval, p.image.space, args[0], &abi.Timeval.fromMicros(time.realtimeUs()));
            if (args[1] != 0) try copy.writeUserValue([2]i32, p.image.space, args[1], &.{ 0, 0 });
            return 0;
        },
        abi.Sys.getrusage => {
            const usage = try proc.accounting.get(p, pid);
            try copy.writeUserValue(abi.Rusage, p.image.space, args[1], &usage.record());
            return 0;
        },
        abi.Sys.times => {
            if (args[0] != 0) try copy.writeUserValue(abi.Tms, p.image.space, args[0], &proc.accounting.times(p));
            return abi.usage.ticks(time.uptimeUs());
        },
        abi.Sys.getpgid => return (try proc.groups.query(p, pid)).pgid,
        abi.Sys.getsid => return (try proc.groups.query(p, pid)).sid,
        abi.Sys.setpgid => {
            try proc.groups.assign(p, pid, signed(args[1]));
            return 0;
        },
        abi.Sys.setsid => return try proc.groups.createSession(p),
        abi.Sys.wait4 => {
            const result = try proc.waitChild(p, try Request.wait4(pid, args[2]));
            if (result.pid != 0 and args[1] != 0)
                try copy.writeUserValue(i32, p.image.space, args[1], &result.wstatus);
            try writeUsage(p, args[3], result);
            return result.pid;
        },
        abi.Sys.waitid => {
            const request = try Request.waitid(args[0], args[1], args[3]);
            const result = try proc.waitChild(p, request);
            try writeUsage(p, args[4], result);
            if (args[2] != 0) try copy.writeUserValue(abi.SigInfo, p.image.space, args[2], &result.info());
            return 0;
        },
        else => unreachable,
    }
}
