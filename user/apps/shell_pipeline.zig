//! Userspace shell wait state. The shell owns each direct child exactly
//! once. A pipeline is stopped only when every surviving member is stopped.

const std = @import("std");

/// Observable state of a command or two-command pipeline.
pub const State = enum { running, stopped, done };

/// Preserve the last command's final status even if it exits first.
pub const Pipeline = struct {
    pids: [2]u32 = .{ 0, 0 },
    stopped: [2]u8 = .{ 0, 0 },
    last: usize = 0,
    status: i32 = 0,
    killed: u8 = 0,

    /// Track a direct child in pipeline order.
    pub fn add(self: *Pipeline, index: usize, pid: u32) void {
        self.pids[index] = pid;
        self.last = index;
    }

    /// Record one wait4 transition. A released PID cannot match again.
    pub fn update(self: *Pipeline, pid: u32, status: i32) bool {
        if (pid == 0) return false;
        const i = std.mem.indexOfScalar(u32, &self.pids, pid) orelse return false;
        if (status == 0xffff) {
            self.stopped[i] = 0;
        } else if (status & 0xff == 0x7f) {
            self.stopped[i] = @truncate(@as(u32, @bitCast(status)) >> 8);
        } else {
            self.pids[i] = 0;
            self.stopped[i] = 0;
            if (i == self.last) self.status = status;
            if (status & 127 != 0) self.killed = @intCast(status & 127);
        }
        return true;
    }

    /// After a successful SIGCONT, a child may exit before WCONTINUED.
    pub fn resumed(self: *Pipeline) void {
        self.stopped = .{ 0, 0 };
    }

    /// Return the job state when one or both commands change status.
    pub fn state(self: *const Pipeline) State {
        var live = false;
        for (self.pids, self.stopped) |pid, sig| {
            if (pid == 0) continue;
            if (sig == 0) return .running;
            live = true;
        }
        return if (live) .stopped else .done;
    }
};

test "a stopped or exited peer never hides a running pipeline member" {
    var job: Pipeline = .{};
    job.add(0, 7);
    job.add(1, 9);
    try std.testing.expect(!job.update(42, 0));
    try std.testing.expect(job.update(9, 0x147f));
    try std.testing.expectEqual(State.running, job.state());
    try std.testing.expect(job.update(7, 0x157f));
    try std.testing.expectEqual(State.stopped, job.state());
    try std.testing.expect(job.update(7, 0xffff));
    try std.testing.expectEqual(State.running, job.state());
    try std.testing.expect(job.update(7, 2));
    try std.testing.expectEqual(State.stopped, job.state());
    job.resumed();
    try std.testing.expectEqual(State.running, job.state());
    try std.testing.expect(job.update(9, 256));
    try std.testing.expectEqual(State.done, job.state());
    try std.testing.expectEqual(2, job.killed);
    try std.testing.expectEqual(256, job.status);
}

test "a pipeline remembers the last command when the leader exits later" {
    var job: Pipeline = .{};
    job.add(0, 23);
    job.add(1, 25);
    try std.testing.expect(job.update(25, 0));
    try std.testing.expect(!job.update(25, 1));
    try std.testing.expectEqual(State.running, job.state());
    try std.testing.expect(job.update(23, 13));
    try std.testing.expectEqual(State.done, job.state());
    try std.testing.expectEqual(0, job.status);
    try std.testing.expectEqual(13, job.killed);
}
