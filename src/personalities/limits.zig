//! Layer 4 Linux resource limits. Copy the replacement before the
//! exchange so both pointers may alias. Usercopy never holds a kernel lock.

const p = @import("../abi/posix.zig");
const copy = @import("../mm/usercopy.zig");
const proc = @import("../subsystems/proc/process.zig");
const common = @import("posix_common.zig");

/// Share one exchange between the legacy operations and prlimit64.
pub fn dispatch(owner: *proc.Process, nr: u64, args: [6]u64) i64 {
    const both = nr == p.Sys.prlimit64;
    const pid: i32 = if (both) @bitCast(@as(u32, @truncate(args[0]))) else 0;
    const resource: u32 = @truncate(if (both) args[1] else args[0]);
    const input = if (both) args[2] else args[1];
    const output = if (both) args[3] else args[1];
    const space = owner.image.space;
    const update = if (nr == p.Sys.setrlimit or (both and input != 0))
        copy.readUserValue(p.Rlimit, space, input) catch return p.negErrno(.EFAULT)
    else
        null;
    const old = proc.resources.exchange(owner, pid, resource, update) catch |err| {
        if (err == error.RaiseLimit) return p.negErrno(.EPERM);
        if (err == error.FixedLimit) return p.negErrno(.EOPNOTSUPP);
        return common.mapError(err);
    };
    if (nr == p.Sys.getrlimit or (both and output != 0))
        copy.writeUserValue(p.Rlimit, space, output, &old) catch return p.negErrno(.EFAULT);
    return 0;
}
