//! Userspace system logging. An owner holds the descriptor and storage
//! for each reader or sender. Returned records borrow the reader buffer.
//! Parsers are also usable without a running kernel or an allocator.

const std = @import("std");
const api = @import("posix.zig");
const local = @import("local.zig");
const Deadline = @import("events.zig").Deadline;
const p = @import("cater_abi").posix;
const k = @import("cater_abi").kmsg;

/// Parsing and safe output of received syslog datagrams.
pub const record = @import("syslog_record.zig");

const levels = [_][]const u8{ "emerg", "alert", "crit", "err", "warning", "notice", "info", "debug" };
const facilities = [_][]const u8{
    "kern",   "user",   "mail",     "daemon", "auth",   "syslog", "lpr",    "news",
    "uucp",   "cron",   "authpriv", "ftp",    "ntp",    "audit",  "alert",  "clock",
    "local0", "local1", "local2",   "local3", "local4", "local5", "local6", "local7",
};

fn number(comptime T: type, text: []const u8) !T {
    if (text.len == 0) return error.InvalidPriority;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.InvalidPriority;
    return std.fmt.parseInt(T, text, 10) catch error.InvalidPriority;
}

/// Parse a severity name, common alias or three-bit number.
pub fn level(text: []const u8) !u3 {
    for (levels, 0..) |label, i| if (std.ascii.eqlIgnoreCase(text, label)) return @intCast(i);
    if (std.ascii.eqlIgnoreCase(text, "warn")) return 4;
    if (std.ascii.eqlIgnoreCase(text, "error")) return 3;
    if (std.ascii.eqlIgnoreCase(text, "panic")) return 0;
    return number(u3, text);
}

/// Parse a syslog facility name or its numeric value.
pub fn facility(text: []const u8) !u8 {
    for (facilities, 0..) |label, i| if (std.ascii.eqlIgnoreCase(text, label)) return @intCast(i);
    return number(u8, text);
}

/// A level alone selects LOG_USER. A numeric priority includes both fields.
pub fn priority(text: []const u8) !u16 {
    if (std.mem.indexOfScalar(u8, text, '.')) |i|
        return (@as(u16, try facility(text[0..i])) << 3) | try level(text[i + 1 ..]);
    if (text.len > 0 and std.ascii.isDigit(text[0])) return try number(u11, text);
    return 8 | @as(u16, try level(text));
}

/// Decode a severity list. A trailing plus includes more urgent levels.
pub fn levelMask(text: []const u8) !u8 {
    var bits: u8 = 0;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        const plus = std.mem.endsWith(u8, part, "+");
        const bit = @as(u8, 1) << try level(if (plus) part[0 .. part.len - 1] else part);
        bits |= if (plus) bit | (bit - 1) else bit;
    }
    return bits;
}

/// Preserve unknown facility numbers in formatted output.
pub fn writePriority(w: *std.Io.Writer, value: u16) !void {
    const fac = value >> 3;
    if (fac < facilities.len) try w.writeAll(facilities[fac]) else try w.print("{d}", .{fac});
    try w.print(".{s}", .{levels[value & 7]});
}

/// Independent character-device cursor. A lost window reports Overrun
/// exactly once before resuming at the oldest retained record.
pub const Reader = struct {
    fd: i32,
    buffer: [k.record_limit]u8 = undefined,

    /// Choose the oldest record, the clear boundary or the next new record.
    pub fn init(start: enum { oldest, cleared, end }) !Reader {
        const fd = api.open("/dev/kmsg", p.O_RDONLY | p.O_CLOEXEC | p.O_NONBLOCK, 0);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = api.close(@intCast(fd));
        const whence: u32 = switch (start) {
            .oldest => p.SEEK_SET,
            .cleared => p.SEEK_DATA,
            .end => p.SEEK_END,
        };
        if (api.lseek(@intCast(fd), 0, whence) != 0) return error.SeekFailed;
        return .{ .fd = @intCast(fd) };
    }

    /// Release the description.
    pub fn deinit(self: *Reader) void {
        _ = api.close(self.fd);
        self.fd = -1;
    }

    /// Read one record, waiting at most timeout_ns. Pass zero to drain
    /// without blocking and null to wait without a timeout.
    pub fn next(self: *Reader, timeout_ns: ?u64) !?k.Message {
        const deadline = try Deadline.init(timeout_ns);
        while (true) {
            const got = api.read(self.fd, &self.buffer);
            if (got > 0) return try k.parse(self.buffer[0..@intCast(got)]);
            if (got == p.negErrno(.EPIPE)) return error.Overrun;
            if (got != p.negErrno(.EAGAIN) and got != p.negErrno(.EINTR)) return error.ReadFailed;
            var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
            if (!try deadline.wait(&fds)) return null;
            if (fds[0].revents & (p.POLLIN | p.POLLERR) == 0) return error.PollFailed;
        }
    }
};

/// A stream of atomic records to /dev/kmsg or an AF_UNIX receiver.
/// Pathname sends resolve the endpoint each time so a service can restart.
pub const Sender = struct {
    fd: i32,
    peer: ?local.Address,

    /// Use a null path for /dev/kmsg. Other names are local sockets.
    pub fn init(path: ?[]const u8) !Sender {
        const peer = if (path) |name| try local.Address.pathname(name) else null;
        const fd = if (peer == null) api.open("/dev/kmsg", p.O_WRONLY | p.O_CLOEXEC, 0) else local.socket(p.SOCK_DGRAM | p.SOCK_CLOEXEC);
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = @intCast(fd), .peer = peer };
    }

    /// Close this sender.
    pub fn deinit(self: *Sender) void {
        _ = api.close(self.fd);
        self.fd = -1;
    }

    /// Send a tagged message without splitting a record across writes.
    pub fn send(self: *const Sender, pri: u16, tag: []const u8, message: []const u8) !void {
        if (pri > 2047) return error.InvalidPriority;
        var buf: [k.text_limit]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try w.print("<{d}>", .{if (pri < 8) pri | 8 else pri});
        if (tag.len != 0) try w.print("{s}: ", .{tag});
        try w.writeAll(message);
        const bytes = w.buffered();
        const rc = if (self.peer) |*peer| local.sendTo(self.fd, bytes, &.{}, p.MSG_NOSIGNAL, peer) else api.write(self.fd, bytes);
        if (rc == p.negErrno(.ECONNREFUSED) or rc == p.negErrno(.ENOENT)) return error.NoReceiver;
        if (rc != bytes.len) return error.SendFailed;
    }
};

test "facility and severity names round trip through numeric priorities" {
    for (0..2048) |n| {
        var buf: [32]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try writePriority(&w, @intCast(n));
        try std.testing.expectEqual(n, try priority(w.buffered()));
    }
    try std.testing.expectEqual(11, try priority("ERROR"));
    try std.testing.expectEqual(190, try priority("LOCAL7.info"));
    try std.testing.expectEqual(8, try priority("8"));
    for ([_][]const u8{ "", "none", "2048", "256.info", "u.7", "user.", ".warn", "syslog.8", "0x1", "-1", "user.1.2" }) |bad|
        try std.testing.expectError(error.InvalidPriority, priority(bad));
}

test "severity selectors include urgent records and reject empty components" {
    try std.testing.expectEqual(0b10011111, try levelMask("warn+,debug"));
    try std.testing.expectEqual(255, try levelMask("7+"));
    try std.testing.expectEqual(0b110, try levelMask("alert,crit,alert"));
    for ([_][]const u8{ "8", "+", ",info", "warn,,debug", "debug,", "crit++" }) |bad|
        try std.testing.expectError(error.InvalidPriority, levelMask(bad));
}
