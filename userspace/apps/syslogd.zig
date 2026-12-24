//! Userspace foreground syslog receiver. Only this thread reads the
//! socket or rotates the output. Block control signals before binding.
//! Remove the socket by identity and dispose of every received descriptor.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const local = cater.local;
const io = cater.io;
const eq = std.mem.eql;
const record = cater.logs.record;
const File = @import("syslog_file.zig").File;
const usage =
    \\usage: syslogd [-n] [-v] [-u socket] [-K|-O file] [-s KiB] [-b copies]
    \\               [-l level] [--count N] [--timeout idle]
    \\  Foreground only. Defaults to /dev/log and /tmp/messages.
    \\  -O -  stdout    -K  /dev/kmsg    -l  accept this severity and higher
    \\  -s 0  no rotation    -b 0  truncate in place    -v  announce readiness
    \\  HUP reopens the file. INT and TERM release the bound socket.
    \\
;

const Plan = struct {
    path: [:0]const u8 = "/dev/log",
    output: [:0]const u8 = "/tmp/messages",
    kernel: bool = false,
    verbose: bool = false,
    limit: u64 = 200 * 1024,
    copies: u8 = 1,
    level: u3 = 7,
    count: u64 = std.math.maxInt(u64),
    idle: ?u64 = null,

    fn parse(args: []const [:0]const u8) !Plan {
        var plan = Plan{};
        var explicit = false;
        var rotate = false;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (eq(u8, opt, "-n")) continue;
            if (eq(u8, opt, "-v")) {
                plan.verbose = true;
                continue;
            }
            if (eq(u8, opt, "-K")) {
                plan.kernel = true;
                continue;
            }
            i += 1;
            if (i == args.len or args[i].len == 0) return error.MissingValue;
            const val = args[i];
            if (eq(u8, opt, "-O")) {
                plan.output = val;
                explicit = true;
            } else if (eq(u8, opt, "-u")) {
                plan.path = val;
            } else if (eq(u8, opt, "-s")) {
                plan.limit = @as(u64, try std.fmt.parseInt(u32, val, 10)) * 1024;
                rotate = true;
            } else if (eq(u8, opt, "-b")) {
                plan.copies = try std.fmt.parseInt(u8, val, 10);
                if (plan.copies > 32) return error.BadCount;
                rotate = true;
            } else if (eq(u8, opt, "-l")) {
                plan.level = try cater.logs.level(val);
            } else if (eq(u8, opt, "--count")) {
                plan.count = try std.fmt.parseInt(u64, val, 10);
                if (plan.count == 0) return error.BadCount;
            } else if (eq(u8, opt, "--timeout")) {
                plan.idle = try @import("duration.zig").parse(val);
                if (plan.idle == 0) return error.BadTimeout;
            } else return error.InvalidOption;
        }
        if (plan.kernel and (explicit or rotate)) return error.Conflict;
        if (eq(u8, plan.output, "-") and rotate) return error.Conflict;
        return plan;
    }
};

const Sink = struct {
    file: File,
    kernel: ?cater.logs.Sender = null,

    fn open(plan: *const Plan) !Sink {
        var self = Sink{ .file = .{ .name = plan.output, .limit = plan.limit, .copies = plan.copies } };
        if (plan.kernel) self.kernel = try cater.logs.Sender.init(null) else try self.file.reopen();
        return self;
    }

    fn close(self: *Sink) void {
        if (self.kernel) |*sender| sender.deinit() else self.file.close();
    }

    fn write(self: *Sink, cred: p.Ucred, pri: u16, message: []const u8) !void {
        var line: [4 * 4096 + 192]u8 = undefined;
        var out = std.Io.Writer.fixed(&line);
        if (self.kernel == null) {
            var now: p.Timespec = .{};
            if (api.clockGettime(p.CLOCK_REALTIME, &now) != 0) return error.ClockFailed;
            try cater.datetime.render(&out, now, "%FT%TZ ");
            try cater.logs.writePriority(&out, pri);
            try out.writeByte(' ');
        }
        try out.print("pid={d} uid={d} gid={d} ", .{ cred.pid, cred.uid, cred.gid });
        if (self.kernel) |*sender| {
            try record.forward(&out, message);
            return sender.send(pri, "", out.buffered());
        }
        try record.write(&out, message);
        try out.writeByte('\n');
        try self.file.write(out.buffered());
    }
};

fn receive(fd: i32, sink: *Sink, level: u3) !bool {
    var packet: [4096]u8 = undefined;
    var info = local.Received{};
    defer info.close();
    const n = local.receive(fd, &packet, &info, p.MSG_CMSG_CLOEXEC);
    if (n == p.negErrno(.EAGAIN) or n == p.negErrno(.EINTR)) return false;
    if (n < 0) return error.ReceiveFailed;
    if (info.flags & (p.MSG_TRUNC | p.MSG_CTRUNC) != 0 or info.credentials == null) {
        io.eprint("syslogd: dropped incomplete datagram\n", .{});
        return true;
    }
    const msg = record.parse(packet[0..@intCast(n)]);
    if (msg.text.len != 0 and msg.pri & 7 <= level) try sink.write(info.credentials.?, msg.pri, msg.text);
    return true;
}

fn serve(plan: *const Plan, env: cater.command.Environment) !u8 {
    const mask = p.signalBit(p.SIGHUP) | p.signalBit(p.SIGINT) | p.signalBit(p.SIGTERM);
    var old: u64 = 0;
    if (api.sigprocmask(p.SIG_BLOCK, &mask, &old) != 0) return error.SignalMask;
    defer _ = api.sigprocmask(p.SIG_SETMASK, &old, null);
    const ctl = api.signalfd(-1, &mask, p.O_NONBLOCK | p.O_CLOEXEC);
    if (ctl < 0) return error.SignalFd;
    defer _ = api.close(@intCast(ctl));
    const name = try local.Address.pathname(plan.path);
    const rc = local.socket(p.SOCK_DGRAM | p.SOCK_CLOEXEC | p.SOCK_NONBLOCK);
    if (rc < 0) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    defer _ = api.close(fd);
    if (local.passCredentials(fd, true) != 0) return error.Credentials;
    if (local.bind(fd, &name) != 0) return error.BindFailed;
    defer {
        const status = cater.native.localUnlink(fd);
        if (status < 0 and status != p.negErrno(.ENOENT)) io.eprint("syslogd: unlink failed ({d})\n", .{status});
    }
    var sink = try Sink.open(plan);
    defer sink.close();
    try cater.service.ready(env);
    if (plan.verbose) {
        try io.writeFully(1, "listening ");
        try io.writeEscaped(1, plan.path);
        try io.writeFully(1, "\n");
    }
    var fds = [_]p.PollFd{ .{ .fd = @intCast(ctl), .events = p.POLLIN }, .{ .fd = fd, .events = p.POLLIN } };
    var left = plan.count;
    var deadline = try cater.events.Deadline.init(plan.idle);
    while (left != 0) {
        if (!try deadline.wait(&fds)) return 124;
        if (fds[0].revents & p.POLLIN != 0) {
            var signals: [3]p.SignalFdInfo = undefined;
            const n = cater.events.readSignals(@intCast(ctl), &signals);
            if (n < 0) return error.SignalRead;
            for (signals[0..@intCast(n)]) |signal| {
                if (signal.signo != p.SIGHUP) return 0;
                if (sink.kernel == null) try sink.file.reopen();
            }
        }
        if (fds[1].revents & p.POLLIN != 0) {
            if (try receive(fd, &sink, plan.level)) {
                left -= 1;
                deadline = try cater.events.Deadline.init(plan.idle);
            }
        } else if (fds[1].revents != 0) return error.PollFailed;
    }
    return 0;
}

/// Run one foreground listener and release its socket on every normal exit.
pub fn main(args: []const [:0]const u8, env: cater.command.Environment) u8 {
    if (args.len == 2 and eq(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = Plan.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    return serve(&plan, env) catch |err| {
        io.eprint("syslogd: {s}\n", .{@errorName(err)});
        return 1;
    };
}
