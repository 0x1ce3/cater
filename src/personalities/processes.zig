//! Layer 4 Linux process membership and child waits. Decode signed IDs at
//! the ABI boundary. The executive returns copied values and releases its
//! lifecycle lock before any access to caller memory.

const abi = @import("../abi/posix.zig");
const proc = @import("../subsystems/proc/process.zig");
const copy = @import("../mm/usercopy.zig");
const Request = proc.children.Request;

fn signed(raw: u64) i32 {
    return @truncate(@as(i64, @bitCast(raw)));
}

/// Query or change group identity, or collect a child transition.
pub fn dispatch(p: *proc.Process, nr: u64, args: [6]u64) !i64 {
    const pid = signed(args[0]);
    switch (nr) {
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
                try copy.writeUserValue(i32, p.address_space, args[1], &result.wstatus);
            return result.pid;
        },
        abi.Sys.waitid => {
            const request = try Request.waitid(args[0], args[1], args[3]);
            // The fifth raw argument requests resource accounting. Reject
            // it before consuming status until CPU accounting is available.
            if (args[4] != 0) return abi.negErrno(.EOPNOTSUPP);
            const result = try proc.waitChild(p, request);
            if (args[2] != 0) try copy.writeUserValue(abi.SigInfo, p.address_space, args[2], &result.info());
            return 0;
        },
        else => unreachable,
    }
}
