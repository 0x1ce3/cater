//! Userspace fork barrier. The parent closes the last writer after
//! assigning the foreground or installing a child CPU deadline.
//! Children hold no writers while blocked and never inherit the gate on exec.

const api = @import("posix.zig");
const p = @import("cater_abi").posix;

fds: [2]i32 = .{ -1, -1 },

const Gate = @This();

/// Create one barrier before forking any pipeline members.
pub fn open(self: *Gate) !void {
    if (api.pipe2(&self.fds, p.O_CLOEXEC) != 0) return error.Pipe;
}

/// Close both parent handles on success or rollback. Safe to defer.
pub fn release(self: *Gate) void {
    for (&self.fds) |*fd| {
        if (fd.* >= 0) _ = api.close(fd.*);
        fd.* = -1;
    }
}

/// In a child, join the group before waiting for the parent to finish
/// setup. Zero creates a new group. Null keeps the inherited group.
pub fn join(self: *const Gate, pgid: ?u32) !void {
    if (api.close(self.fds[1]) != 0) return error.Gate;
    defer _ = api.close(self.fds[0]);
    if (pgid) |group| if (api.setpgid(0, group) != 0) return error.Group;
    var byte: [1]u8 = undefined;
    while (true) {
        const rc = api.read(self.fds[0], &byte);
        if (rc == 0) return;
        if (rc != p.negErrno(.EINTR)) return error.Gate;
    }
}
