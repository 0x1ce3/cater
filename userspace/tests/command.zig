//! Userspace command-test support. A Child owns its merged stdout and
//! stderr pipe and must be joined exactly once. Every read is bounded.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const assert = @import("support.zig").assert;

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

/// Check optional input, exact or partial output, and the exit status.
pub fn captureTool(argv: [:null]const ?[*:0]const u8, input: ?[]const u8, code: u8, expected: []const u8, exact: bool) void {
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "tool: pipe");
    var source: [2]i32 = undefined;
    if (input) |data| {
        assert(data.len <= 1024 and api.pipe2(&source, 0) == 0, "tool: input pipe");
        assert(api.write(source[1], data) == data.len and api.close(source[1]) == 0, "tool: input");
    }
    const pid = api.fork();
    assert(pid >= 0, "tool: fork");
    if (pid == 0) {
        _ = api.close(fds[0]);
        if (api.dup3(fds[1], 1, 0) != 1 or api.dup3(fds[1], 2, 0) != 2) api.exitGroup(126);
        _ = api.close(fds[1]);
        if (input != null) {
            if (api.dup3(source[0], 0, 0) != 0) api.exitGroup(126);
            _ = api.close(source[0]);
        }
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve(argv[0].?, argv.ptr, &envp);
        api.exitGroup(127);
    }
    _ = api.close(fds[1]);
    if (input != null) _ = api.close(source[0]);
    var buf: [1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        assert(total < buf.len, "tool: too much output");
        const n = api.read(fds[0], buf[total..]);
        assert(n >= 0, "tool: capture");
        if (n == 0) break;
        total += @intCast(n);
    }
    _ = api.close(fds[0]);
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid, "tool: wait");
    const matches = if (exact or expected.len == 0) mem.eql(u8, buf[0..total], expected) else mem.indexOf(u8, buf[0..total], expected) != null;
    if (!matches or status != @as(i32, code) << 8) {
        cater.io.eprint("tool {s} {s} status={d} output={s}\n", .{ mem.span(argv[0].?), if (argv.len > 1) mem.span(argv[1].?) else "", status, buf[0..total] });
        assert(false, "tool: tool result");
    }
}

/// Capture both output streams from the actual installed command.
pub fn tool(argv: [:null]const ?[*:0]const u8, code: u8, expected: []const u8) void {
    captureTool(argv, null, code, expected, false);
}

/// Require identical output under both musl link modes.
pub fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        captureTool(&.{ path, flag }, null, 0, expected, true);
}
