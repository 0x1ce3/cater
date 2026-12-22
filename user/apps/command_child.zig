//! Userspace command-test support. A Child owns its merged stdout and
//! stderr pipe and must be joined exactly once. Every read is bounded.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const assert = @import("test_support.zig").assert;

fn close(fd: i32) void {
    assert(api.close(fd) == 0, "command: close");
}

/// Captured output from a running foreground command.
pub const Child = struct {
    pid: i32,
    fd: i32,

    /// Execute a command with both output streams on the same pipe.
    pub fn start(args: [:null]const ?[*:0]const u8) Child {
        return startWithInput(args, null);
    }

    /// Redirect a close-on-exec input for a controlled shutdown.
    pub fn startWithInput(args: [:null]const ?[*:0]const u8, input: ?i32) Child {
        var pipe: [2]i32 = undefined;
        assert(api.pipe2(&pipe, p.O_CLOEXEC) == 0, "command: child pipe");
        const pid = api.fork();
        assert(pid >= 0, "command: child fork");
        if (pid == 0) {
            if (input) |fd| {
                if (api.dup3(fd, 0, 0) != 0) api.exitGroup(126);
            }
            if (api.dup3(pipe[1], 1, 0) != 1 or api.dup3(pipe[1], 2, 0) != 2) api.exitGroup(126);
            const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
            _ = api.execve(args[0].?, args.ptr, &envp);
            api.exitGroup(127);
        }
        close(pipe[1]);
        return .{ .pid = @intCast(pid), .fd = pipe[0] };
    }

    /// Require the next bytes without consuming later output.
    pub fn output(self: Child, expected: []const u8) void {
        var buf: [512]u8 = undefined;
        assert(expected.len <= buf.len, "command: expectation length");
        var used: usize = 0;
        var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
        while (used < expected.len) {
            if (api.poll(&fds, 3000) != 1) break;
            const count = api.read(self.fd, buf[used..expected.len]);
            if (count <= 0) break;
            used += @intCast(count);
        }
        if (!mem.eql(u8, buf[0..used], expected)) {
            cater.io.eprint("child {d} expected '{s}' got '{s}'\n", .{ self.pid, expected, buf[0..used] });
            assert(false, "command: command output");
        }
    }

    /// Optionally terminate a follower, then check EOF and its wait status.
    pub fn finish(self: Child, stop: bool) void {
        if (stop) assert(api.kill(@intCast(self.pid), p.SIGTERM) == 0, "command: terminate follower");
        self.join(if (stop) p.SIGTERM else 0);
    }

    /// Wait for the expected encoded exit status after a graceful stop.
    pub fn join(self: Child, expected: i32) void {
        var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
        assert(api.poll(&fds, 3000) == 1, "command: child exit");
        var extra: [64]u8 = undefined;
        const got = api.read(self.fd, &extra);
        if (got > 0) cater.io.eprint("child extra '{s}'\n", .{extra[0..@intCast(got)]});
        assert(got == 0, "command: extra child output");
        close(self.fd);
        var status: i32 = -1;
        assert(api.wait4(self.pid, &status, 0) == self.pid, "command: child wait");
        assert(status == expected, "command: child status");
    }
};
