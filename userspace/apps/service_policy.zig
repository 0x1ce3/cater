//! Userspace service configuration and lifecycle policy. PID 1 owns the
//! live table. Parsed records contain no pointers into temporary input,
//! so a complete replacement can be validated before changing a child.

const std = @import("std");
const parser = @import("shell_parser.zig");
const eql = std.mem.eql;

/// Limits keep configuration, an update and the packet buffers on PID 1's stack.
pub const capacity = 8;
/// Maximum configuration length including spaces, comments and line breaks.
pub const max_file = 3072;
/// Persisted source consumed at boot.
pub const config_path = "/data/services.conf";
/// A control packet starts with the verb and a newline, then its argument.
pub const max_packet = max_file + 32;
/// Reserved normal exit of the console shell started with --init.
pub const poweroff_status = 100;
/// Supported operations on PID 1's control socket.
pub const Action = enum { status, start, stop, restart, reload, apply, enable, disable, ready, wait };

/// Names also identify private log files in /tmp.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 24 or !std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
    return true;
}

/// Validate the entire request before looking up a service or modifying state.
pub const Request = struct {
    action: Action,
    arg: []const u8,

    /// The argument borrows the packet until the reply has been sent.
    pub fn parse(packet: []const u8) !Request {
        if (packet.len > max_packet) return error.BadRequest;
        const nl = std.mem.indexOfScalar(u8, packet, '\n') orelse return error.BadRequest;
        const action = std.meta.stringToEnum(Action, packet[0..nl]) orelse return error.BadRequest;
        const arg = packet[nl + 1 ..];
        const ok = switch (action) {
            .reload => arg.len == 0,
            .apply => arg.len <= max_file,
            .status => arg.len == 0 or validName(arg),
            .start, .stop, .restart, .enable, .disable, .ready, .wait => validName(arg),
        };
        if (!ok) return error.BadRequest;
        return .{ .action = action, .arg = arg };
    }
};

const Restart = enum { never, @"on-failure", always };

/// A normalized command and owned arguments. No shell runs during parsing.
pub const Spec = struct {
    bytes: [parser.max_line + 1]u8 = undefined,
    end: u16,
    name_len: u8,
    first: u16,
    auto: bool,
    restart: Restart,

    notify: bool,
    requires_offset: u16,
    requires_len: u8,
    mode_offset: u16,
    mode_len: u16,
    line_number: u16,

    fn parse(line: []const u8, offset: usize, number: usize) !Spec {
        var spec: Spec = undefined;
        const parsed = try parser.parse(line, &spec.bytes);
        if (parsed.count != 1 or parsed.output != null or parsed.background) return error.InvalidCommand;
        const args = parsed.stages[0].args();
        if (args.len < 4 or !validName(args[0])) return error.InvalidService;
        spec.auto = if (eql(u8, args[1], "auto")) true else if (eql(u8, args[1], "manual")) false else return error.InvalidStartup;
        spec.restart = std.meta.stringToEnum(Restart, args[2]) orelse return error.InvalidPolicy;
        // Neither a valid name nor a mode can contain quoted whitespace.
        // Preserve the exact source span so enable and disable can edit one word.
        var words = std.mem.tokenizeAny(u8, line, " \t");
        _ = words.next().?;
        const mode = words.next().?;
        spec.mode_offset = @intCast(offset + (@intFromPtr(mode.ptr) - @intFromPtr(line.ptr)));
        spec.mode_len = @intCast(mode.len);
        spec.line_number = @intCast(number);
        const base = @intFromPtr(&spec.bytes);
        spec.notify = false;
        spec.requires_offset = 0;
        spec.requires_len = 0;
        var first: usize = 3;
        const prefix = "requires=";
        while (first < args.len) : (first += 1) {
            const word = args[first];
            if (eql(u8, word, "notify")) {
                if (spec.notify) return error.DuplicateOption;
                spec.notify = true;
            } else if (std.mem.startsWith(u8, word, prefix)) {
                if (spec.requires_len != 0) return error.DuplicateOption;
                const deps = word[prefix.len..];
                if (deps.len == 0) return error.InvalidDependency;
                spec.requires_offset = @intCast(@intFromPtr(deps.ptr) - base);
                spec.requires_len = @intCast(deps.len);
            } else break;
        }
        if (first == args.len or args[first].len < 2 or args[first][0] != '/') return error.AbsolutePathRequired;
        for (args[first..]) |arg| if (arg.len > 255) return error.ArgumentTooLong;
        const last = args[args.len - 1];
        spec.name_len = @intCast(args[0].len);
        spec.first = @intCast(@intFromPtr(args[first].ptr) - base);
        spec.end = @intCast(@intFromPtr(last.ptr) - base + last.len + 1);
        return spec;
    }

    /// Unique key within one configuration.
    pub fn name(self: *const Spec) []const u8 {
        return self.bytes[0..self.name_len];
    }

    /// Names are stored in the same owned record as the command.
    pub fn requires(self: *const Spec) []const u8 {
        return self.bytes[self.requires_offset..][0..self.requires_len];
    }

    /// Compare executable and arguments independently of supervision policy.
    pub fn sameCommand(self: *const Spec, other: *const Spec) bool {
        return self.notify == other.notify and eql(u8, self.bytes[self.first..self.end], other.bytes[other.first..other.end]);
    }

    /// Fill a null-terminated exec vector borrowing this record through execve.
    pub fn argv(self: *const Spec, out: *[parser.max_args:null]?[*:0]const u8) void {
        var start: usize = self.first;
        var n: usize = 0;
        while (start < self.end) : (n += 1) {
            const ptr: [*:0]const u8 = @ptrCast(self.bytes[start..].ptr);
            out[n] = ptr;
            start += std.mem.len(ptr) + 1;
        }
        out[n] = null;
    }
};

/// Staging area for one complete configuration.
pub const Plan = struct {
    records: [capacity]Spec = undefined,
    count: usize = 0,
    order: [capacity]usize = undefined,

    fn index(self: *const Plan, name: []const u8) ?usize {
        for (self.records[0..self.count], 0..) |*spec, i| {
            if (eql(u8, name, spec.name())) return i;
        }
        return null;
    }

    fn validate(self: *Plan, number: *usize) !void {
        const Set = std.bit_set.Static(capacity);
        var edges: [capacity]Set = @splat(.empty);
        for (self.records[0..self.count], 0..) |*spec, i| {
            number.* = spec.line_number;
            if (spec.requires_len == 0) continue;
            var names = std.mem.splitScalar(u8, spec.requires(), ',');
            while (names.next()) |name| {
                if (!validName(name)) return error.InvalidDependency;
                const j = self.index(name) orelse return error.UnknownDependency;
                if (edges[i].isSet(j)) return error.DuplicateDependency;
                edges[i].set(j);
            }
        }
        // Follow unresolved edges from each entry. The first back edge
        // identifies an actual cycle even if another service depends on it.
        var complete = Set.empty;
        for (0..self.count) |root| {
            if (complete.isSet(root)) continue;
            var stack: [capacity]usize = undefined;
            var pending = Set.empty;
            var depth: usize = 1;
            stack[0] = root;
            while (depth != 0) {
                const i = stack[depth - 1];
                pending.set(i);
                const unmet = edges[i].differenceWith(complete);
                if (unmet.findFirstSet()) |j| {
                    if (pending.isSet(j)) {
                        number.* = self.records[i].line_number;
                        return error.DependencyCycle;
                    }
                    stack[depth] = j;
                    depth += 1;
                } else {
                    self.order[complete.count()] = i;
                    complete.set(i);
                    pending.unset(i);
                    depth -= 1;
                }
            }
        }
    }

    /// Replace exactly one startup mode in the original validated file.
    pub fn setStartup(self: *const Plan, input: []const u8, name: []const u8, auto: bool, out: *[max_file]u8) ![]const u8 {
        const spec = &self.records[self.index(name) orelse return error.UnknownService];
        if (spec.auto == auto) return input;
        const from = spec.mode_offset;
        const to = from + spec.mode_len;
        const mode: []const u8 = if (auto) "auto" else "manual";
        return std.fmt.bufPrint(out, "{s}{s}{s}", .{ input[0..from], mode, input[to..] }) catch error.ConfigurationTooLarge;
    }

    /// Report a one-based failing line. Zero denotes a file-wide error.
    pub fn parse(self: *Plan, input: []const u8, number: *usize) !void {
        self.count = 0;
        number.* = 0;
        if (input.len > max_file) return error.ConfigurationTooLarge;
        var lines = std.mem.splitScalar(u8, input, '\n');
        while (lines.next()) |raw| {
            number.* += 1;
            if (std.mem.indexOfScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidText;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (self.count == capacity) return error.TooManyServices;
            const spec = try Spec.parse(line, @intFromPtr(line.ptr) - @intFromPtr(input.ptr), number.*);
            for (self.records[0..self.count]) |*record| {
                if (eql(u8, record.name(), spec.name())) return error.DuplicateName;
            }
            self.records[self.count] = spec;
            self.count += 1;
        }
        try self.validate(number);
        number.* = 0;
    }
};

/// Times are monotonic milliseconds. Exit and stop decisions are kept
/// separate so a deliberate stop cannot trigger an automatic restart.
pub const State = struct {
    pid: u32 = 0,
    phase: enum { stopped, waiting, starting, running, timeout, stopping, failed } = .stopped,
    due: u64 = 0,
    started: u64 = 0,
    starts: u32 = 0,
    failures: u8 = 0,
    last: ?u8 = null,
    restart_after_stop: bool = false,

    /// A manual start clears the rapid-failure limit.
    pub fn start(self: *State) void {
        self.failures = 0;
        if (self.phase == .stopping) {
            self.restart_after_stop = true;
        } else if (self.pid == 0) {
            self.phase = .waiting;
            self.due = 0;
        }
    }

    /// Return true only for the first TERM request for a live child.
    pub fn stop(self: *State, restart: bool, now: u64) bool {
        self.restart_after_stop = restart;
        self.failures = 0;
        if (self.pid == 0) {
            self.phase = if (restart) .waiting else .stopped;
            self.due = 0;
            return false;
        }
        if (self.phase == .stopping) return false;
        self.phase = .stopping;
        self.due = now +| 1000;
        return true;
    }

    /// Register a fork result before reaping the next SIGCHLD batch.
    pub fn launched(self: *State, pid: u32, now: u64) void {
        self.pid = pid;
        self.phase = .running;
        self.started = now;
        self.starts +|= 1;
    }

    /// A notifying service cannot release its dependents before it is ready.
    pub fn awaitReady(self: *State, now: u64) void {
        self.phase = .starting;
        self.due = now +| 3000;
    }

    /// Only the live session can acknowledge the current generation.
    pub fn ready(self: *State, session: i64, now: u64) !void {
        if (self.phase != .starting or self.due <= now) return error.NotStarting;
        if (session != self.pid) return error.WrongSession;
        self.phase = .running;
        self.due = 0;
    }

    /// Kill an unresponsive process once, then let wait4 own its exit.
    pub fn expired(self: *State, now: u64) bool {
        if (self.due > now or (self.phase != .starting and self.phase != .stopping)) return false;
        if (self.phase == .starting) self.phase = .timeout;
        self.due = std.math.maxInt(u64);
        return true;
    }

    /// Schedule at most four retries after a short run. A service which
    /// survives ten seconds earns a fresh retry budget.
    pub fn exited(self: *State, policy: Restart, status: u8, now: u64) void {
        const code: u8 = switch (self.phase) {
            .timeout => 124,
            .starting => if (status == 0) 125 else status,
            else => status,
        };
        self.pid = 0;
        self.last = code;
        if (self.phase == .stopping) {
            self.phase = if (self.restart_after_stop) .waiting else .stopped;
            self.due = 0;
            return;
        }
        if (now -| self.started >= 10_000) self.failures = 0;
        if (policy == .never or (policy == .@"on-failure" and code == 0)) {
            self.phase = if (code == 0) .stopped else .failed;
            return;
        }
        if (self.failures >= 4) {
            self.phase = .failed;
            return;
        }
        self.phase = .waiting;
        self.due = now +| (@as(u64, 250) << @intCast(self.failures));
        self.failures += 1;
    }
};

test "service records survive moving the plan and preserve quoted arguments" {
    var plan: Plan = .{};
    var line: usize = 0;
    try plan.parse("# test\r\nlogs auto on-failure /bin/syslogd -O '/data/a b'\r\njob manual never /bin/echo ''\n", &line);
    const copy = plan;
    try plan.parse("", &line);
    try std.testing.expectEqual(2, copy.count);
    try std.testing.expectEqualStrings("logs", copy.records[0].name());
    var args: [parser.max_args:null]?[*:0]const u8 = undefined;
    copy.records[0].argv(&args);
    try std.testing.expectEqualStrings("/data/a b", std.mem.span(args[2].?));
    try std.testing.expect(args[3] == null);
    copy.records[1].argv(&args);
    try std.testing.expectEqualStrings("", std.mem.span(args[1].?));
    try std.testing.expect(args[2] == null);
}

test "reject ambiguous configurations and invalid requests before execution" {
    var plan: Plan = .{};
    var line: usize = 0;
    for ([_][]const u8{ "foo auto always /bin/true", "bar auto bad /bin/true", "bad auto never ls", "bad auto always /bin/x | y", "bad auto always /bin/x > /tmp/z", "bad auto never /bin/x &", "../bad auto never /bin/x", "#\x00" }) |bad| {
        var buf: [128]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&buf, "foo manual never /bin/true\n{s}", .{bad});
        if (plan.parse(bytes, &line)) return error.UnexpectedSuccess else |_| {}
        try std.testing.expectEqual(2, line);
    }
    for ([_][]const u8{ "start", "restart\n", "stop\n..", "reload\nx", "status\na\nb", "exec\n/bin/sh" }) |bad|
        try std.testing.expectError(error.BadRequest, Request.parse(bad));
}

test "restart budget, healthy runtime and explicit stop are independent" {
    var s: State = .{};
    s.start();
    var now: u64 = 0;
    for ([_]u64{ 250, 500, 1000, 2000 }) |delay| {
        s.launched(2, now);
        s.exited(.@"on-failure", 137, now);
        now += delay;
        try std.testing.expectEqual(now, s.due);
    }
    s.launched(3, now);
    s.exited(.always, 1, now);
    try std.testing.expect(s.phase == .failed);
    s.start();
    s.launched(4, now);
    try std.testing.expect(s.stop(true, now));
    try std.testing.expect(!s.stop(false, now));
    s.exited(.always, 143, now);
    try std.testing.expect(s.phase == .stopped);
    s.launched(5, now);
    s.exited(.@"on-failure", 0, now);
    try std.testing.expect(s.phase == .stopped);
    s.failures = 4;
    s.launched(6, now);
    s.exited(.always, 0, now + 10_001);
    try std.testing.expect(s.phase == .waiting and s.failures == 1);
}

test "service configuration limits and command changes" {
    var line: usize = 0;
    var plan: Plan = .{};
    const full = "a auto always /bin/a\nb auto never /bin/b\nc manual never /bin/c\nd manual never /bin/d\n" ++
        "e auto always /bin/e\nf auto never /bin/f\ng manual never /bin/g\nh manual never /bin/h\n";
    try plan.parse(full, &line);
    try std.testing.expectEqual(capacity, plan.count);
    const saved = plan.records[0];
    try std.testing.expectError(error.TooManyServices, plan.parse(full ++ "i auto never /bin/i", &line));
    try std.testing.expectEqual(9, line);
    try plan.parse("a manual never '/bin/a'", &line);
    try std.testing.expect(saved.sameCommand(&plan.records[0]));
    try plan.parse("a auto always /bin/a -v", &line);
    try std.testing.expect(!saved.sameCommand(&plan.records[0]));
    const large: [max_file + 1]u8 = @splat(' ');
    try std.testing.expectError(error.ConfigurationTooLarge, plan.parse(&large, &line));
    try std.testing.expectEqual(0, line);
    try std.testing.expectError(error.InvalidText, plan.parse("#\xff", &line));
    try std.testing.expectError(error.UnclosedQuote, plan.parse("bad auto always /bin/a 'x", &line));
    try std.testing.expectEqualStrings("job", (try Request.parse("restart\njob")).arg);
}

test "service plans resolve forward references and reject broken chains with a source line" {
    var plan: Plan = .{};
    var line: usize = 0;
    try plan.parse("web auto always requires=db,logs /web\n" ++
        "logs auto never notify /bin/syslogd\n" ++
        "db manual never notify requires=logs /bin/db\n", &line);
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, plan.order[0..3]);
    try std.testing.expectEqualStrings("db,logs", plan.records[0].requires());
    try std.testing.expect(plan.records[1].notify);
    try std.testing.expectError(error.UnknownDependency, plan.parse("\nweb auto never requires=missing /w", &line));
    try std.testing.expectEqual(2, line);
    try std.testing.expectError(error.DependencyCycle, plan.parse("# loop\nweb auto never requires=db /w\ndb manual never requires=web /d", &line));
    try std.testing.expectEqual(3, line);
    try std.testing.expectError(error.DependencyCycle, plan.parse("w auto never requires=w /w", &line));
    try std.testing.expectError(error.DuplicateDependency, plan.parse("w auto never requires=x,x /w\nx manual never /x", &line));
    try std.testing.expectError(error.InvalidDependency, plan.parse("w auto never requires=,w /w", &line));
    try std.testing.expectError(error.DuplicateOption, plan.parse("w auto never notify notify /w", &line));
    try std.testing.expectError(error.AbsolutePathRequired, plan.parse("w auto never notify", &line));
}

test "an isolated startup edit preserves comments, quoting, arguments and newlines" {
    const first = "# auto is a comment\r\n\t'web'\t";
    const last = " never /bin/echo 'auto manual'\r\nother manual never /bin/sh";
    const input = first ++ "'man'ual" ++ last;
    var plan: Plan = .{};
    var line: usize = 0;
    try plan.parse(input, &line);
    var out: [max_file]u8 = undefined;
    try std.testing.expectEqualStrings(first ++ "auto" ++ last, try plan.setStartup(input, "web", true, &out));
    try std.testing.expectEqualStrings(input, try plan.setStartup(input, "web", false, &out));
    try std.testing.expectError(error.UnknownService, plan.setStartup(input, "gone", true, &out));
    const run = "w auto never /w\n#";
    var full: [max_file]u8 = @splat('x');
    @memcpy(full[0..run.len], run);
    try plan.parse(&full, &line);
    try std.testing.expectError(error.ConfigurationTooLarge, plan.setStartup(&full, "w", false, &out));
    try std.testing.expectError(error.BadRequest, Request.parse("disable\n"));
    try std.testing.expectError(error.BadRequest, Request.parse("ready\nbad/service"));
}

test "readiness belongs to one session and a missed deadline uses the retry budget" {
    var s: State = .{};
    s.launched(42, 40);
    s.awaitReady(40);
    try std.testing.expectError(error.WrongSession, s.ready(43, 41));
    try s.ready(42, 42);
    try std.testing.expect(!s.expired(8000));
    try std.testing.expectError(error.NotStarting, s.ready(42, 42));
    s.exited(.always, 0, 100);
    s.launched(43, 400);
    s.awaitReady(400);
    try std.testing.expect(!s.expired(3399));
    try std.testing.expectError(error.NotStarting, s.ready(43, 3400));
    try std.testing.expect(s.expired(3400));
    try std.testing.expect(!s.expired(3401));
    s.exited(.@"on-failure", 137, 3410);
    try std.testing.expect(s.phase == .waiting and s.last == 124 and s.due == 3910);
    s.launched(44, 4000);
    s.awaitReady(4000);
    s.exited(.never, 0, 4100);
    try std.testing.expect(s.phase == .failed and s.last == 125);
}
