//! Interactive userspace job control. The shell thread owns every slot,
//! serializes child state changes with wait4 and blocks job-control signals
//! until the original mask has been restored in each new command.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const io = cater.io;
const parser = @import("shell_parser.zig");
const arg = @import("signal_arg.zig");
const Pipeline = @import("shell_pipeline.zig").Pipeline(parser.max_stages);
const modes_request = p.tty.TCSETS;

const Job = struct {
    number: usize = 0,
    group: u32 = 0,
    order: u64 = 0,
    commands: Pipeline = .{},
    text: [parser.max_line]u8 = undefined,
    len: usize = 0,
    modes: ?p.tty.Termios = null,

    fn print(self: *const Job, fd: i32, label: []const u8) void {
        var buf: [384]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "[{d}] {s}  pgid={d}  {s}\n", .{
            self.number, label, self.group, self.text[0..self.len],
        }) catch unreachable;
        io.writeAll(fd, line);
    }

    fn report(self: *const Job, fd: i32) void {
        self.print(fd, switch (self.commands.state()) {
            .running => "Running",
            .stopped => "Stopped",
            .done => "Done",
        });
    }

    fn signal(self: *Job, sig: u32) !void {
        if (self.commands.state() == .done or self.group <= 1 or api.killpg(self.group, sig) != 0)
            return error.NoSuchJob;
        if (sig == p.SIGCONT) self.commands.resumed();
    }

    fn abort(self: *Job) void {
        // A failed fork or group assignment can leave some children in
        // the shell's group. Roll back by PID while the gate is closed.
        for (self.commands.pids) |pid| {
            if (pid != 0) _ = api.kill(pid, p.SIGKILL);
        }
        for (self.commands.pids) |pid| {
            if (pid == 0) continue;
            while (api.wait4(@intCast(pid), null, 0) == p.negErrno(.EINTR)) {}
        }
        self.number = 0;
    }
};

const watch_mask = p.signalBit(p.SIGCHLD) | p.signalBit(p.SIGINT) | p.signalBit(p.SIGQUIT) |
    p.signalBit(p.SIGTSTP) | p.signalBit(p.SIGTTIN) | p.signalBit(p.SIGTTOU);

/// The foreground session, saved terminal and bounded table of jobs.
pub const Manager = struct {
    jobs: [16]Job = @splat(.{}),
    sequence: u64 = 0,
    shell: u32 = 0,
    previous: u32 = 0,
    inherited: u64 = 0,
    original: p.tty.Termios = .{},
    signals: i32 = -1,

    /// Set up interactive job control only on a controlling terminal.
    /// A nested background shell must wait for its parent's handoff.
    pub fn start(self: *Manager) !void {
        // An inherited SIG_IGN for SIGCHLD would discard all wait records.
        if (api.sigaction(p.SIGCHLD, &.{}, null) != 0) return error.ChildSignals;
        const group = api.getpgid(0);
        var foreground = api.tcgetpgrp(0);
        if (foreground == p.negErrno(.ENOTTY)) return;
        if (group <= 0 or foreground <= 0) return error.Terminal;
        if (foreground != group) {
            if (api.kill(@intCast(api.getpid()), p.SIGTTIN) != 0) return error.Background;
            foreground = api.tcgetpgrp(0);
            if (foreground != group) return error.Background;
        }
        if (api.tcgetattr(0, &self.original) != 0) return error.Terminal;
        if (api.sigprocmask(p.SIG_BLOCK, &watch_mask, &self.inherited) != 0) return error.SignalMask;
        self.signals = @intCast(api.signalfd(-1, &watch_mask, p.O_NONBLOCK | p.O_CLOEXEC));
        if (self.signals < 0) return error.SignalFd;
        self.previous = @intCast(group);
        self.shell = @intCast(api.getpid());
        if (group != self.shell and api.setpgid(0, 0) != 0) return error.Group;
        if (api.tcsetpgrp(0, self.shell) != 0) return error.Foreground;
    }

    /// Release the session and notify every live job on exit or EOF.
    pub fn finish(self: *Manager) void {
        self.collect();
        for (&self.jobs) |*job| {
            if (job.number == 0 or job.commands.state() == .done) continue;
            job.signal(p.SIGHUP) catch continue;
            if (job.commands.state() == .stopped) job.signal(p.SIGCONT) catch {};
        }
        if (self.shell != 0) {
            _ = api.tcsetattr(0, modes_request, &self.original);
            if (self.previous != self.shell) _ = api.tcsetpgrp(0, self.previous);
            _ = api.close(self.signals);
        }
    }

    fn record(self: *Manager, pid: u32, status: i32) void {
        for (&self.jobs) |*job| {
            if (job.number != 0 and job.commands.update(pid, status)) return;
        }
    }

    fn collect(self: *Manager) void {
        while (true) {
            var status: i32 = 0;
            const pid = api.wait4(-1, &status, p.WNOHANG | p.WUNTRACED | p.WCONTINUED);
            if (pid == p.negErrno(.EINTR)) continue;
            if (pid <= 0) return;
            self.record(@intCast(pid), status);
        }
    }

    // SIGCHLD is coalesced. Clear the descriptor before collecting all
    // waitable changes, so a racing transition leaves a wakeup pending.
    fn drain(self: *Manager) !bool {
        var interrupted = false;
        var records: [6]p.SignalFdInfo = undefined;
        while (true) {
            const n = cater.events.readSignals(self.signals, &records);
            if (n == p.negErrno(.EAGAIN)) break;
            if (n <= 0) return error.SignalFd;
            for (records[0..@intCast(n)]) |item| {
                if (item.signo != p.SIGCHLD) interrupted = true;
            }
        }
        self.collect();
        return interrupted;
    }

    /// Wait for a line and reap asynchronous jobs even at an idle prompt.
    pub fn readLine(self: *Manager, buf: []u8) ?[]const u8 {
        if (self.shell == 0) return io.readLine(buf);
        var fds = [_]p.PollFd{
            .{ .fd = 0, .events = p.POLLIN },
            .{ .fd = self.signals, .events = p.POLLIN },
        };
        while (true) {
            const n = api.poll(&fds, -1);
            if (n == p.negErrno(.EINTR)) continue;
            if (n <= 0) return null;
            if (fds[1].revents != 0 and (self.drain() catch return null)) return buf[0..0];
            if (fds[0].revents != 0) return io.readLine(buf);
        }
    }

    fn allocate(self: *Manager, line: []const u8) !*Job {
        self.collect();
        var slot: ?usize = null;
        for (&self.jobs, 0..) |*job, i| {
            if (job.number == 0) {
                slot = i;
                break;
            }
            if (job.commands.state() == .done and (slot == null or job.order < self.jobs[slot.?].order))
                slot = i;
        }
        const i = slot orelse return error.JobTableFull;
        const job = &self.jobs[i];
        self.sequence +%= 1;
        job.* = .{ .number = i + 1, .order = self.sequence, .len = line.len };
        @memcpy(job.text[0..line.len], line);
        return job;
    }

    fn select(self: *Manager, key: ?[]const u8) !*Job {
        if (key) |name| {
            if (name.len < 2 or name[0] != '%') return error.ExpectedJob;
            const n = arg.decimal(name[1..]) catch return error.ExpectedJob;
            if (n < 1 or n > self.jobs.len or self.jobs[n - 1].number == 0) return error.NoSuchJob;
            return &self.jobs[n - 1];
        }
        var selected: ?*Job = null;
        for (&self.jobs) |*job| {
            if (job.number == 0 or job.commands.state() == .done) continue;
            if (selected == null or selected.?.order < job.order) selected = job;
        }
        return selected orelse error.NoSuchJob;
    }

    fn runForeground(self: *Manager, job: *Job, gate: ?*cater.JobGate) !void {
        var saved: p.tty.Termios = undefined;
        if (self.shell != 0) {
            if (api.tcgetattr(0, &saved) != 0 or api.tcsetpgrp(0, job.group) != 0) return error.Foreground;
        }
        defer if (self.shell != 0) {
            if (api.tcsetpgrp(0, self.shell) != 0) io.eprint("sh: cannot recover terminal\n", .{});
            // Let a successful stty persist. A stopped or signaled program
            // may have left echo or canonical input disabled mid-command.
            if (job.commands.state() != .done or job.commands.killed != 0)
                _ = api.tcsetattr(0, modes_request, &saved);
        };
        if (gate) |barrier| {
            barrier.release();
        } else {
            if (job.modes) |modes| {
                if (api.tcsetattr(0, modes_request, &modes) != 0) return error.Terminal;
            }
            if (job.commands.state() == .stopped) try job.signal(p.SIGCONT);
            job.print(2, "Foreground");
        }
        while (job.commands.state() == .running) {
            var status: i32 = 0;
            const pid = api.wait4(-1, &status, p.WUNTRACED | p.WCONTINUED);
            if (pid == p.negErrno(.EINTR)) continue;
            if (pid <= 0) return error.Wait;
            self.record(@intCast(pid), status);
        }
        if (job.commands.state() == .stopped) {
            var modes: p.tty.Termios = undefined;
            if (self.shell != 0 and api.tcgetattr(0, &modes) == 0) job.modes = modes;
            job.report(2);
        } else {
            const sig = job.commands.status & 127;
            if (sig != 0) io.eprint("sh: terminated by signal {d}\n", .{sig});
            job.number = 0;
        }
    }

    /// Only the previous read end and one new pipe are needed at any fork.
    /// Keep children behind the gate until every fork and group assignment
    /// succeeds, including pipelines launched without a controlling terminal.
    pub fn launch(self: *Manager, line: []const u8, parsed: *const parser.Line, comptime exec: anytype) !void {
        if (parsed.background and self.shell == 0) return error.NoTerminal;
        const job = try self.allocate(line);
        var gate: cater.JobGate = .{};
        defer gate.release();
        var input: i32 = -1;
        defer closeFd(&input);
        errdefer job.abort();
        const gated = self.shell != 0 or parsed.count > 1;
        if (gated) try gate.open();
        for (parsed.stages[0..parsed.count], 0..) |*stage, i| {
            const final = i + 1 == parsed.count;
            var next: [2]i32 = .{ -1, -1 };
            defer for (&next) |*fd| closeFd(fd);
            if (!final and api.pipe2(&next, p.O_CLOEXEC) != 0) return error.Pipe;
            const pid = api.fork();
            if (pid < 0) return error.Fork;
            if (pid == 0) {
                if (gated) gate.join(if (self.shell != 0) job.group else null) catch api.exitGroup(126);
                if (self.shell != 0 and api.sigprocmask(p.SIG_SETMASK, &self.inherited, null) != 0) api.exitGroup(126);
                closeFd(&next[0]);
                if (input >= 0 and api.dup3(input, 0, 0) < 0) api.exitGroup(126);
                if (next[1] >= 0 and api.dup3(next[1], 1, 0) < 0) api.exitGroup(126);
                closeFd(&input);
                closeFd(&next[1]);
                exec(stage.args(), if (final) parsed.output else null);
            }
            const child: u32 = @intCast(pid);
            job.commands.add(i, child);
            if (self.shell != 0) {
                if (i == 0) job.group = child;
                if (api.setpgid(child, job.group) != 0) return error.Group;
            }
            closeFd(&input);
            input = next[0];
            next[0] = -1;
        }
        if (parsed.background) {
            job.report(1);
            gate.release();
        } else try self.runForeground(job, &gate);
    }

    fn closeFd(fd: *i32) void {
        if (fd.* >= 0) _ = api.close(fd.*);
        fd.* = -1;
    }

    fn wait(self: *Manager, job: *Job) !void {
        var signals = [_]p.PollFd{.{ .fd = self.signals, .events = p.POLLIN }};
        while (job.commands.state() == .running) {
            const n = api.poll(&signals, -1);
            if (n == p.negErrno(.EINTR)) continue;
            if (n < 0) return error.Wait;
            if (try self.drain()) return error.Interrupted;
        }
        job.report(1);
        if (job.commands.state() == .done) job.number = 0;
    }

    /// List, foreground, resume, wait for or signal a shell job. An
    /// explicit numeric kill target is a positive PID, never a broadcast.
    pub fn builtin(self: *Manager, args: []const [:0]const u8) !void {
        self.collect();
        const name = args[0];
        if (std.mem.eql(u8, name, "kill")) {
            if (args.len < 2 or args.len > 3) return error.Usage;
            const sig = if (args.len == 2) p.SIGTERM else blk: {
                if (args[1].len < 2 or args[1][0] != '-') return error.Usage;
                break :blk arg.signal(args[1][1..]) catch return error.InvalidSignal;
            };
            const to = args[args.len - 1];
            if (std.mem.startsWith(u8, to, "%")) return (try self.select(to)).signal(sig);
            const pid = arg.decimal(to) catch return error.ExpectedPid;
            if (pid == 0 or pid > std.math.maxInt(i32)) return error.ExpectedPid;
            if (api.kill(@intCast(pid), sig) != 0) return error.Signal;
            return;
        }
        if (self.shell == 0) return error.NoTerminal;
        if (std.mem.eql(u8, name, "jobs")) {
            if (args.len != 1) return error.Usage;
            for (&self.jobs) |*job| {
                if (job.number == 0) continue;
                job.report(1);
                if (job.commands.state() == .done) job.number = 0;
            }
            return;
        }
        if (args.len > 2) return error.Usage;
        if (std.mem.eql(u8, name, "wait")) {
            if (args.len == 2) return self.wait(try self.select(args[1]));
            for (&self.jobs) |*job| {
                if (job.number != 0) try self.wait(job);
            }
            return;
        }
        const job = try self.select(if (args.len == 2) args[1] else null);
        if (job.commands.state() == .done) return error.NoSuchJob;
        if (std.mem.eql(u8, name, "fg")) return self.runForeground(job, null);
        if (job.commands.state() != .stopped) return error.AlreadyRunning;
        try job.signal(p.SIGCONT);
        job.report(1);
    }
};
