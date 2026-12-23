//! Userspace service supervisor. PID 1 serializes child transitions and
//! configuration publication. A service gets its own session, an EOF
//! input and a regular output file, never the shell's controlling terminal.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const io = cater.io;
const local = cater.local;
const config = @import("service_io.zig");
const policy = @import("service_policy.zig");
const Spec = policy.Spec;
const Plan = policy.Plan;
const Writer = std.Io.Writer;

const Entry = struct {
    spec: Spec,
    state: policy.State = .{},
    removed: bool = false,

    fn stop(self: *Entry, restart: bool, now: u64) void {
        if (self.state.stop(restart, now)) signal(self.state.pid, p.SIGTERM);
    }

    fn launch(self: *Entry, now: u64) void {
        const child = api.fork();
        if (child == 0) {
            execService(&self.spec) catch |err| {
                io.eprint("init: {s}: {s}\n", .{ self.spec.name(), @errorName(err) });
                api.exitGroup(126);
            };
        }
        self.state.launched(if (child > 0) @intCast(child) else 0, now);
        if (child < 0) self.state.exited(self.spec.restart, 125, now);
    }

    fn status(self: *const Entry, writer: *Writer) !void {
        const s = &self.state;
        try writer.print("{s} {s} pid={d} starts={d} last={?d} {s} {s}\n", .{
            self.spec.name(),                                          @tagName(s.phase),           s.pid, s.starts, s.last,
            if (self.spec.auto) @as([]const u8, "auto") else "manual", @tagName(self.spec.restart),
        });
    }
};

fn signal(pid: u32, sig: u32) void {
    // An immediate stop can race the child's setsid. No other process
    // owns the freshly allocated PID before the leader is reaped.
    if (api.killpg(pid, sig) < 0) _ = api.kill(pid, sig);
}

fn execService(spec: *const Spec) !noreturn {
    if (api.setsid() < 0) return error.Session;
    const input = api.open("/dev/null", p.O_RDONLY | p.O_CLOEXEC, 0);
    if (input < 0 or api.dup3(@intCast(input), 0, 0) < 0) return error.Input;
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "/tmp/{s}.log", .{spec.name()}, 0);
    const output = api.open(path.ptr, p.O_WRONLY | p.O_CREAT | p.O_APPEND | p.O_CLOEXEC | p.O_NONBLOCK | p.O_NOFOLLOW, 0o600);
    if (output < 0) return error.Log;
    const fd: i32 = @intCast(output);
    var stat: p.Stat = undefined;
    if (api.fstat(fd, &stat) < 0 or stat.st_mode & p.S_IFMT != p.S_IFREG) return error.Log;
    if (api.dup3(fd, 1, 0) < 0 or api.dup3(fd, 2, 0) < 0) return error.Log;
    if (api.sigprocmask(p.SIG_SETMASK, &@as(u64, 0), null) < 0) return error.SignalMask;
    var args: [@import("shell_parser.zig").max_args:null]?[*:0]const u8 = undefined;
    spec.argv(&args);
    const env = [_:null]?[*:0]const u8{"PATH=/bin:/usr/bin"};
    const rc = api.execve(args[0].?, &args, &env);
    io.eprint("init: exec failed ({d})\n", .{rc});
    api.exitGroup(if (rc == p.negErrno(.ENOENT)) 127 else 126);
}

/// Keep a retiring generation until its children have actually exited.
pub const Manager = struct {
    entries: [policy.capacity * 2]?Entry = @splat(null),

    fn find(self: *Manager, name: []const u8) ?*Entry {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (std.mem.eql(u8, entry.spec.name(), name)) return entry;
        };
        return null;
    }

    fn checkSpace(self: *Manager, plan: *const Plan) !void {
        var used = plan.count;
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.state.pid == 0) continue;
            for (plan.records[0..plan.count]) |*spec| {
                if (std.mem.eql(u8, entry.spec.name(), spec.name())) break;
            } else used += 1;
        };
        if (used > self.entries.len) return error.Busy;
    }

    fn reconcile(self: *Manager, plan: *const Plan, now: u64) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            for (plan.records[0..plan.count]) |*spec| {
                if (std.mem.eql(u8, entry.spec.name(), spec.name())) break;
            } else {
                entry.removed = true;
                entry.stop(false, now);
                if (entry.state.pid == 0) slot.* = null;
            }
        };
        for (plan.records[0..plan.count]) |*spec| {
            if (self.find(spec.name())) |entry| {
                if (entry.removed or !entry.spec.sameCommand(spec)) {
                    entry.stop(spec.auto, now);
                } else if (entry.spec.auto != spec.auto) {
                    if (spec.auto) entry.state.start() else entry.stop(false, now);
                }
                entry.spec = spec.*;
                entry.removed = false;
            } else {
                for (&self.entries) |*slot| {
                    if (slot.* != null) continue;
                    slot.* = .{ .spec = spec.* };
                    if (spec.auto) slot.*.?.state.start();
                    break;
                } else unreachable;
            }
        }
    }

    fn load(self: *Manager, source: ?[]const u8, now: u64, line: *usize) !usize {
        var data: [policy.max_file + 1]u8 = undefined;
        const bytes = source orelse try config.read(policy.config_path, &data);
        var plan: Plan = .{};
        try plan.parse(bytes, line);
        try self.checkSpace(&plan);
        if (source != null) try config.publish(bytes, now);
        self.reconcile(&plan, now);
        return plan.count;
    }

    /// Invalid or absent boot configuration must leave a usable shell.
    pub fn boot(self: *Manager, now: u64) void {
        var line: usize = 0;
        _ = self.load(null, now, &line) catch |err| {
            if (err != error.MissingConfiguration) io.eprint("init: services.conf line {d}: {s}\n", .{ line, @errorName(err) });
            return;
        };
    }

    /// Cancel pending restarts and give each live group its TERM grace period.
    pub fn stopAll(self: *Manager, now: u64) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| entry.stop(false, now);
    }

    /// PID 1 may power off after the last tracked leader has been reaped.
    pub fn idle(self: *const Manager) bool {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.state.pid != 0) return false;
        };
        return true;
    }

    /// Reap the leader first and discard descendants left in its group.
    pub fn exited(self: *Manager, pid: u32, code: u8, now: u64) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.state.pid != pid) continue;
            _ = api.killpg(pid, p.SIGKILL);
            entry.state.exited(entry.spec.restart, code, now);
            if (entry.removed) slot.* = null;
            return;
        };
    }

    /// Run due transitions and return the earliest remaining deadline.
    pub fn advance(self: *Manager, now: u64) u64 {
        var next: u64 = std.math.maxInt(u64);
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            const s = &entry.state;
            if (s.phase == .waiting and s.due <= now) entry.launch(now);
            if (s.phase == .stopping and s.due <= now) {
                signal(s.pid, p.SIGKILL);
                s.due = std.math.maxInt(u64);
            }
            if (s.phase == .waiting or s.phase == .stopping) next = @min(next, s.due);
        };
        return next;
    }

    fn command(self: *Manager, request: policy.Request, now: u64, line: *usize, output: *Writer) !void {
        if (request.action == .apply or request.action == .reload) {
            const count = try self.load(if (request.action == .apply) request.arg else null, now, line);
            try output.print("loaded {d} services\n", .{count});
            return;
        }
        if (request.action == .status and request.arg.len == 0) {
            var found = false;
            for (&self.entries) |*slot| if (slot.*) |*entry| {
                if (entry.removed) continue;
                try entry.status(output);
                found = true;
            };
            if (!found) try output.writeAll("no services configured\n");
            return;
        }
        const entry = self.find(request.arg) orelse return error.UnknownService;
        if (entry.removed) return error.UnknownService;
        switch (request.action) {
            .status => {},
            .start => entry.state.start(),
            .restart => entry.stop(true, now),
            .stop => entry.stop(false, now),
            else => unreachable,
        }
        _ = self.advance(now);
        try entry.status(output);
    }

    /// Consume at most one complete request. Never let a stalled client
    /// block the reaper or retain a received descriptor in PID 1.
    pub fn serve(self: *Manager, fd: i32, now: u64) void {
        var data: [policy.max_packet]u8 = undefined;
        var received: local.Received = .{};
        const n = local.receive(fd, &data, &received, p.MSG_CMSG_CLOEXEC);
        defer received.close();
        if (n <= 0) return;
        var reply: [policy.max_packet]u8 = undefined;
        reply[0] = 0;
        var out = Writer.fixed(reply[1..]);
        var line: usize = 0;
        const request = if (received.count != 0 or received.flags & (p.MSG_CTRUNC | p.MSG_TRUNC) != 0)
            error.BadRequest
        else
            policy.Request.parse(data[0..@intCast(n)]);
        const result = if (request) |r| self.command(r, now, &line, &out) else |err| err;
        result catch |err| {
            reply[0] = 1;
            out = Writer.fixed(reply[1..]);
            if (line != 0) {
                out.print("svc: line {d}: {s}\n", .{ line, @errorName(err) }) catch return;
            } else {
                out.print("svc: {s}\n", .{@errorName(err)}) catch return;
            }
        };
        _ = local.send(fd, reply[0 .. out.buffered().len + 1], &.{}, p.MSG_NOSIGNAL);
    }
};
