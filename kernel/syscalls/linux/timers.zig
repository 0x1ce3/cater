//! Layer 4 Linux timer syscalls. Read each request before any output
//! to tolerate aliased buffers. All user copies run outside spinlocks.

const abi = @import("cater_abi").posix;
const proc = @import("../../process/process.zig");
const timers = proc.timers;
const copy = @import("../../memory/usercopy.zig");

const Destination = struct {
    owner: *proc.Process,
    address: u64,

    fn publish(self: Destination, id: u32) !void {
        try copy.writeUserValue(u32, self.owner.image.space, self.address, &id);
    }
};

/// Decode the seven Linux interval and per-process timer operations.
pub fn dispatch(owner: *proc.Process, nr: u64, args: [6]u64) !i64 {
    const space = owner.image.space;
    const id: u32 = @truncate(args[0]);
    switch (nr) {
        abi.Sys.getitimer => {
            const result = try timers.interval(owner, id, null);
            try copy.writeUserValue(abi.ItimerVal, space, args[1], &result);
        },
        abi.Sys.setitimer => {
            // Linux treats a null replacement as a request to disarm.
            const next = if (args[1] != 0) try copy.readUserValue(abi.ItimerVal, space, args[1]) else abi.ItimerVal{};
            const old = try timers.interval(owner, id, next);
            if (args[2] != 0) try copy.writeUserValue(abi.ItimerVal, space, args[2], &old);
        },
        abi.Sys.timer_create => {
            const event = if (args[1] != 0) try copy.readUserValue(abi.SigEvent, space, args[1]) else null;
            try timers.create(owner, id, event, Destination{ .owner = owner, .address = args[2] }, Destination.publish);
        },
        abi.Sys.timer_gettime => {
            const result = try timers.configure(owner, id, null, false);
            try copy.writeUserValue(abi.ItimerSpec, space, args[1], &result);
        },
        abi.Sys.timer_getoverrun => return try timers.overrun(owner, id),
        abi.Sys.timer_settime => {
            if (args[1] & ~@as(u64, abi.TIMER_ABSTIME) != 0) return error.InvalidArgument;
            const next = try copy.readUserValue(abi.ItimerSpec, space, args[2]);
            const old = try timers.configure(owner, id, next, args[1] != 0);
            if (args[3] != 0) try copy.writeUserValue(abi.ItimerSpec, space, args[3], &old);
        },
        abi.Sys.timer_delete => try timers.remove(owner, id),
        else => unreachable,
    }
    return 0;
}
