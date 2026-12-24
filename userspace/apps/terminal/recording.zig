//! Pure userspace recording arguments and classic script timing records.
//! The caller owns all argument storage. Durations are exact microseconds
//! until the user requests a playback speed adjustment.

const std = @import("std");
const mem = std.mem;
const digits = @import("cater").command.number;
const unit = std.time.us_per_s;
const Args = []const [:0]const u8;
const default_output = "/tmp/typescript";

/// Capture settings. An absent command starts an interactive shell.
pub const Record = struct {
    output: [:0]const u8 = default_output,
    timing: ?[:0]const u8 = null,
    shell: ?[:0]const u8 = null,
    command: Args = &.{},
    quiet: bool = false,
    append: bool = false,
    flush: bool = false,
    status: bool = false,
};

fn operand(args: Args, i: *usize, tail: [:0]const u8) ![:0]const u8 {
    if (tail.len != 0) return tail;
    i.* += 1;
    if (i.* >= args.len) return error.MissingArgument;
    return args[i.*];
}

/// Parse grouped short options. Everything after -- belongs to the child.
pub fn recordArgs(args: Args) !Record {
    var cfg = Record{};
    var output = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (mem.eql(u8, arg, "--")) {
            cfg.command = args[i + 1 ..];
            if (cfg.shell != null or cfg.command.len == 0 or cfg.command[0].len == 0) return error.Command;
            break;
        }
        if (arg.len == 0) return error.MissingPath;
        if (arg[0] != '-') {
            if (output) return error.ExtraFile;
            cfg.output = arg;
            output = true;
            continue;
        }
        if (arg.len == 1) return error.Option;
        for (arg[1..], 2..) |flag, j| switch (flag) {
            'q' => cfg.quiet = true,
            'a' => cfg.append = true,
            'f' => cfg.flush = true,
            'e' => cfg.status = true,
            'c' => {
                if (cfg.shell != null) return error.Command;
                cfg.shell = try operand(args, &i, arg[j..]);
                break;
            },
            't' => {
                if (cfg.timing != null) return error.ExtraFile;
                const name = try operand(args, &i, arg[j..]);
                if (name.len == 0) return error.MissingPath;
                cfg.timing = name;
                break;
            },
            else => return error.Option,
        };
    }
    return cfg;
}

/// Read-only replay settings. The speed is a positive fixed-point divisor.
pub const Replay = struct {
    timing: [:0]const u8,
    output: [:0]const u8 = default_output,
    divisor: u64 = unit,
    maximum: ?u64 = null,
    check: bool = false,

    /// Scale each original delay before applying a per-record cap.
    pub fn delay(self: Replay, us: u64) !u64 {
        const scaled = @as(u128, us) * unit / self.divisor;
        if (self.maximum) |cap| return @intCast(@min(scaled, cap));
        return std.math.cast(u64, scaled) orelse error.Overflow;
    }
};

/// Accept scriptreplay's positional divisor or -d, with an optional delay cap.
pub fn replayArgs(args: Args) !Replay {
    var cfg = Replay{ .timing = "" };
    var divisor: ?u64 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0 or arg[0] != '-') break;
        if (mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        } else if (mem.eql(u8, arg, "--check")) {
            cfg.check = true;
        } else if (mem.startsWith(u8, arg, "-d") and divisor == null) {
            divisor = try digits.scaled(try operand(args, &i, arg[2..]), unit);
        } else if (mem.startsWith(u8, arg, "-m") and cfg.maximum == null) {
            cfg.maximum = try digits.scaled(try operand(args, &i, arg[2..]), unit);
        } else return error.Option;
    }
    if (i >= args.len or args.len - i > 3) return error.Arguments;
    cfg.timing = args[i];
    if (i + 1 < args.len) cfg.output = args[i + 1];
    if (i + 2 < args.len) {
        if (divisor != null) return error.DuplicateDivisor;
        divisor = try digits.scaled(args[i + 2], unit);
    }
    cfg.divisor = divisor orelse unit;
    if (cfg.divisor == 0 or cfg.timing.len == 0 or cfg.output.len == 0) return error.Arguments;
    return cfg;
}

/// One classic output-only timing line. Newlines delimit records on disk.
pub const Frame = struct {
    us: u64,
    bytes: u64,

    /// Encode a nonempty block with six fractional digits.
    pub fn encode(self: Frame, buffer: []u8) ![]const u8 {
        if (self.bytes == 0) return error.EmptyBlock;
        return std.fmt.bufPrint(buffer, "{d}.{d:0>6} {d}\n", .{ self.us / unit, self.us % unit, self.bytes });
    }

    /// Validate both fields before advancing the transcript offset.
    pub fn parse(line: []const u8) !Frame {
        var fields = mem.tokenizeAny(u8, line, " \t");
        const us = try digits.scaled(fields.next() orelse return error.Timing, unit);
        const bytes = try digits.decimal(fields.next() orelse return error.Timing);
        if (fields.next() != null or bytes == 0) return error.Timing;
        return .{ .us = us, .bytes = bytes };
    }
};

/// Checked totals for preflight and replay. Reject out-of-bounds data early.
pub const Summary = struct {
    frames: u64 = 0,
    bytes: u64 = 0,
    us: u64 = 0,
    play_us: u64 = 0,

    /// Advance only after validating the length and both clocks.
    pub fn add(self: *Summary, frame: Frame, size: u64, cfg: Replay) !void {
        if (frame.bytes == 0 or self.bytes > size or frame.bytes > size - self.bytes) return error.SizeMismatch;
        const us = try std.math.add(u64, self.us, frame.us);
        const play_us = try std.math.add(u64, self.play_us, try cfg.delay(frame.us));
        self.* = .{
            .frames = self.frames + 1,
            .bytes = self.bytes + frame.bytes,
            .us = us,
            .play_us = play_us,
        };
    }
};

test "capture options preserve an explicit command and its flags" {
    const t = std.testing;
    const cfg = try recordArgs(&.{ "script", "-aeqft/tmp/t", "/tmp/log", "--", "tty", "-v" });
    try t.expect(cfg.quiet and cfg.flush and cfg.append and cfg.status);
    try t.expectEqualStrings("/tmp/log", cfg.output);
    try t.expectEqualStrings("/tmp/t", cfg.timing.?);
    try t.expectEqualStrings("-v", cfg.command[1]);
    try t.expectEqualStrings("echo hello", (try recordArgs(&.{ "script", "-c", "echo hello" })).shell.?);
    try t.expectEqualStrings(default_output, (try recordArgs(&.{"script"})).output);
    try t.expectError(error.Command, recordArgs(&.{ "script", "-c", "tty", "--", "ls" }));
    try t.expectError(error.Command, recordArgs(&.{ "script", "--" }));
    try t.expectError(error.MissingArgument, recordArgs(&.{ "script", "-qt" }));
    try t.expectError(error.ExtraFile, recordArgs(&.{ "script", "a", "b" }));
}

test "replay delays use exact decimal divisors and cap after scaling" {
    const t = std.testing;
    const cfg = try replayArgs(&.{ "scriptreplay", "-m", "1.25", "-d.5", "tim" });
    try t.expectEqual(2, try cfg.delay(1));
    try t.expectEqual(1_250_000, try cfg.delay(std.math.maxInt(u64)));
    const fast = try replayArgs(&.{ "scriptreplay", "--check", "time", "out", "2.5" });
    try t.expect(fast.check);
    try t.expectEqual(400_000, try fast.delay(unit));
    try t.expectEqual(0, try (try replayArgs(&.{ "scriptreplay", "-m0", "t" })).delay(99));
    try t.expectError(error.Arguments, replayArgs(&.{ "scriptreplay", "t", "out", "0" }));
    try t.expectError(error.DuplicateDivisor, replayArgs(&.{ "scriptreplay", "-d2", "t", "out", "5" }));
    try t.expectError(error.InvalidNumber, replayArgs(&.{ "scriptreplay", "-m0.0000001", "t" }));
}

test "classic timing round trips preserve large counts and subsecond precision" {
    const t = std.testing;
    var storage: [64]u8 = undefined;
    for ([_]u64{ 0, 1, 999_999, 1_200_000, std.math.maxInt(u64) }) |us| {
        const original = Frame{ .us = us, .bytes = std.math.maxInt(u64) };
        const bytes = try original.encode(&storage);
        try t.expectEqual('\n', bytes[bytes.len - 1]);
        try t.expectEqualDeep(original, try Frame.parse(bytes[0 .. bytes.len - 1]));
    }
    try t.expectEqualStrings("0.000041 5\n", try (Frame{ .us = 41, .bytes = 5 }).encode(&storage));
    try t.expectEqual(100_000, (try Frame.parse("0.1\t 6")).us);
    try t.expectError(error.Timing, Frame.parse("1 0"));
    try t.expectError(error.Timing, Frame.parse("1 5 6"));
    try t.expectError(error.InvalidNumber, Frame.parse("2 -5"));
    try t.expectError(error.Overflow, Frame.parse("18446744073709.551616 5"));
}

test "recording bounds and timing overflow leave valid totals unchanged" {
    const t = std.testing;
    const cfg = Replay{ .timing = "t" };
    var sum = Summary{};
    try sum.add(.{ .us = 1, .bytes = 4 }, 5, cfg);
    const old = sum;
    try t.expectError(error.SizeMismatch, sum.add(.{ .us = 1, .bytes = 2 }, 5, cfg));
    try t.expectError(error.Overflow, sum.add(.{ .us = std.math.maxInt(u64), .bytes = 1 }, 5, cfg));
    try t.expectEqualDeep(old, sum);
    try t.expectError(error.Overflow, (Replay{ .timing = "t", .divisor = 1 }).delay(std.math.maxInt(u64)));
}
