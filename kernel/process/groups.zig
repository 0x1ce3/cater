//! Layer 3 process groups and sessions. The process table is the membership
//! index. All borrowed identities and orphan checks stay under its rank-3
//! lifecycle lock. Changes never allocate or retain processes across unlock.

const std = @import("std");
const abi = @import("cater_abi").posix;
const proc = @import("process.zig");
const Process = proc.Process;
const lock = proc.lifecycleLock;

/// Process-wide membership survives exec and the group leader's exit.
pub const Membership = struct {
    pgid: u32,
    sid: u32,

    /// A session leader is also the leader of its initial process group.
    pub fn initial(pid: u32) Membership {
        return .{ .pgid = pid, .sid = pid };
    }
};

/// Process-visible terminal association. A console or PTY embeds this
/// record for its entire lifetime. Both callbacks run under the lifecycle
/// lock and must neither sleep nor acquire that lock recursively.
pub const Control = struct {
    session: u32 = 0,
    foreground_group: u32 = 0,
    releaseLocked: *const fn (*Control) void,
    membershipChangedLocked: *const fn (*Control) void,

    /// Link the session leader before it can become runnable.
    pub fn attachLocked(self: *Control, leader: *Process) void {
        std.debug.assert(leader.controlling_tty == null and self.session == 0);
        self.session = leader.membership.sid;
        self.foreground_group = leader.membership.pgid;
        leader.controlling_tty = self;
    }

    /// Clear every borrowed association before a PTY slot may be reused.
    pub fn clearLocked(self: *Control) u32 {
        const fg = self.foreground_group;
        if (self.session != 0) {
            for (proc.tableLocked()) |entry| {
                const target = entry orelse continue;
                if (target.controlling_tty == self) target.controlling_tty = null;
            }
        }
        self.session = 0;
        self.foreground_group = 0;
        return fg;
    }
};

fn lookupLocked(caller: *Process, pid: i32) !*Process {
    if (pid < 0) return error.NoProcess;
    if (pid == 0) return caller;
    const id: u32 = @intCast(pid);
    if (proc.findLocked(id)) |target| return target;
    if (proc.findTaskLocked(id)) |task| return task.process;
    return error.NoProcess;
}

/// Snapshot membership for a process or any one of its live threads.
pub fn query(caller: *Process, pid: i32) !Membership {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return (try lookupLocked(caller, pid)).membership;
}

/// A group can survive its leader. Its session remains unique across all
/// remaining members, including waitable zombies.
pub fn sessionLocked(pgid: u32) ?u32 {
    for (proc.tableLocked()) |entry| {
        const p = entry orelse continue;
        if (p.state != .detached and p.membership.pgid == pgid) return p.membership.sid;
    }
    return null;
}

fn updateLocked(target: *Process, membership: Membership) void {
    if (target.membership.pgid == membership.pgid and target.membership.sid == membership.sid) return;
    const stopped = StoppedGroups.captureLocked();
    if (target.controlling_tty) |term| term.membershipChangedLocked(term);
    if (target.membership.sid != membership.sid) target.controlling_tty = null;
    target.membership = membership;
    // A blocked group wait may have lost its last eligible child.
    if (proc.findLocked(target.ppid)) |parent| _ = parent.child_exit_wq.wakeAll();
    stopped.resumeOrphansLocked();
}

/// Only the child itself or its parent before a successful exec can move
/// it, and only within the original session.
pub fn assign(caller: *Process, pid: i32, pgid: i32) !void {
    if (pgid < 0) return error.InvalidArgument;
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (pid < 0) return error.NoProcess;
    const target = if (pid == 0) caller else proc.findLocked(@intCast(pid)) orelse return error.NoProcess;
    const sid = caller.membership.sid;
    const group = if (pgid == 0) target.pid else @as(u32, @intCast(pgid));
    if (target != caller) {
        if (target.ppid != caller.pid) return error.NoProcess;
        if (target.membership.sid != sid) return error.GroupDenied;
        if (target.executed) return error.AccessDenied;
    }
    if (target.pid == sid) return error.GroupDenied;
    if (group != target.pid and sessionLocked(group) != sid) return error.GroupDenied;
    updateLocked(target, .{ .pgid = group, .sid = sid });
}

/// Detach from the inherited session unless a group already uses our PID.
pub fn createSession(caller: *Process) !u32 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (sessionLocked(caller.pid) != null) return error.GroupDenied;
    updateLocked(caller, .initial(caller.pid));
    return caller.pid;
}

/// A parent outside the group in the same session prevents orphaning.
/// Reparenting to the system reaper cannot restore job control.
pub fn orphanedLocked(pgid: u32) bool {
    for (proc.tableLocked()) |entry| {
        const member = entry orelse continue;
        if (member.state != .running or member.membership.pgid != pgid or member.adopted) continue;
        const parent = proc.findLocked(member.ppid) orelse continue;
        if (parent.state == .running and parent.membership.sid == member.membership.sid and
            parent.membership.pgid != pgid) return false;
    }
    return true;
}

/// Only groups containing stopped jobs can require a hangup. Snapshot
/// non-orphaned groups before the topology changes, then signal each newly
/// orphaned group once. No other task can stop between the two scans.
pub const StoppedGroups = struct {
    ids: [proc.max_processes]u32 = undefined,
    count: usize = 0,

    /// Capture under the same lock as the following exit or reassignment.
    pub fn captureLocked() StoppedGroups {
        var result = StoppedGroups{};
        for (proc.tableLocked()) |entry| {
            const p = entry orelse continue;
            if (p.state != .running or !p.signals.stopped) continue;
            const pgid = p.membership.pgid;
            if (std.mem.indexOfScalar(u32, result.ids[0..result.count], pgid) != null or orphanedLocked(pgid)) continue;
            result.ids[result.count] = pgid;
            result.count += 1;
        }
        return result;
    }

    /// Notify a newly orphaned group with HUP before CONT.
    pub fn resumeOrphansLocked(self: *const StoppedGroups) void {
        for (self.ids[0..self.count]) |pgid| {
            // Reassigning a stopped member can leave its old group without
            // any stopped job. Recheck before notifying the remaining peers.
            for (proc.tableLocked()) |entry| {
                const p = entry orelse continue;
                if (p.state == .running and p.membership.pgid == pgid and p.signals.stopped) break;
            } else continue;
            if (!orphanedLocked(pgid)) continue;
            proc.signal.groupLocked(pgid, abi.SIGHUP);
            proc.signal.groupLocked(pgid, abi.SIGCONT);
        }
    }
};
