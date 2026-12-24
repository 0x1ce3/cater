//! Shared userspace messages and launch code for scheduler utilities.
//! A successful exec keeps the calling TID and its new settings.

const cater = @import("cater");
const p = cater.abi.posix;
const io = cater.io;

/// Short human-readable policy name for command output.
pub fn name(policy: u32) []const u8 {
    return switch (policy & ~p.SCHED_RESET_ON_FORK) {
        p.SCHED_OTHER => "OTHER",
        p.SCHED_BATCH => "BATCH",
        p.SCHED_IDLE => "IDLE",
        p.SCHED_RR => "RR",
        p.SCHED_FIFO => "FIFO",
        p.SCHED_DEADLINE => "DEADLINE",
        else => "?",
    };
}

/// Explain a failed priority request while preserving the raw errno.
pub fn problem(tool: []const u8, id: u32, rc: i64) u8 {
    const reason: []const u8 = if (rc == p.negErrno(.EPERM))
        "policy change requires permission"
    else if (rc == p.negErrno(.EACCES))
        "nice limit prevents raising priority"
    else if (rc == p.negErrno(.ESRCH))
        "no matching task"
    else if (rc == p.negErrno(.EINVAL))
        "invalid priority or policy"
    else
        "scheduler operation failed";
    io.eprint("{s}: {d}: {s} ({d})\n", .{ tool, id, reason, rc });
    return 1;
}

/// Run the selected command with standard shell failure codes.
pub fn launch(tool: []const u8, cmd: []const [:0]const u8, env: cater.command.Environment) u8 {
    const rc = cater.command.exec(cmd, env);
    io.eprint("{s}: cannot run {s} ({d})\n", .{ tool, cmd[0], rc });
    return if (rc == p.negErrno(.ENOENT)) 127 else 126;
}
