//! Userspace inotify reader. One caller owns the nonblocking descriptor
//! and its pending records. Each decoded name borrows the read buffer
//! until the next call. No kernel structures are visible to the caller.

const std = @import("std");
const api = @import("posix.zig");
const p = @import("cater_abi").posix;
const n = @import("cater_abi").inotify;

fn now() !u64 {
    var t: p.Timespec = .{};
    if (api.clockGettime(p.CLOCK_MONOTONIC, &t) != 0 or t.tv_sec < 0 or t.tv_nsec < 0) return error.ClockFailed;
    return @as(u64, @intCast(t.tv_sec)) *| std.time.ns_per_s +| @as(u64, @intCast(t.tv_nsec));
}

/// Buffered reader for one independent watch set. Use fd with poll or
/// epoll after draining records already buffered by next(0).
pub const Reader = struct {
    fd: i32,
    storage: [4096]u8 = undefined,
    at: usize = 0,
    end: usize = 0,

    /// Create a nonblocking queue that closes on exec.
    pub fn init() !Reader {
        const fd = api.inotifyInit1(p.O_NONBLOCK | p.O_CLOEXEC);
        if (fd < 0) return error.InitFailed;
        return .{ .fd = @intCast(fd) };
    }

    /// Close the queue and all watches still associated with it.
    pub fn deinit(self: *Reader) void {
        _ = api.close(self.fd);
        self.fd = -1;
    }

    /// Install or replace one watch and return its positive identifier.
    pub fn add(self: *const Reader, path: [*:0]const u8, mask: u32) !i32 {
        const wd = api.inotifyAddWatch(self.fd, path, mask);
        if (wd == p.negErrno(.ENOENT)) return error.Missing;
        if (wd == p.negErrno(.ENOSPC)) return error.WatchLimit;
        if (wd == p.negErrno(.EEXIST)) return error.AlreadyWatched;
        if (wd == p.negErrno(.ENOTDIR)) return error.NotDirectory;
        if (wd == p.negErrno(.EOPNOTSUPP)) return error.Unsupported;
        if (wd < 0) return error.WatchFailed;
        return @intCast(wd);
    }

    /// Retire a watch. An ignored event follows any queued notifications.
    pub fn remove(self: *const Reader, wd: i32) !void {
        if (api.inotifyRmWatch(self.fd, wd) != 0) return error.RemoveFailed;
    }

    /// Return the next whole event. A null deadline waits indefinitely,
    /// zero drains without waiting and a finite timeout is in nanoseconds.
    /// A timeout returns null. Overflow is an ordinary event with wd -1.
    pub fn next(self: *Reader, timeout_ns: ?u64) !?n.Event {
        const until = if (timeout_ns) |ns| if (ns != 0) try now() +| ns else 0 else null;
        while (self.at == self.end) {
            const got = api.read(self.fd, &self.storage);
            if (got > 0) {
                self.at = 0;
                self.end = @intCast(got);
                break;
            }
            if (got != p.negErrno(.EAGAIN) and got != p.negErrno(.EINTR)) return error.ReadFailed;
            var remaining: p.Timespec = .{};
            if (until) |deadline| {
                if (deadline == 0) return null;
                const left = deadline -| try now();
                if (left == 0) return null;
                remaining = .{ .tv_sec = @intCast(left / std.time.ns_per_s), .tv_nsec = @intCast(left % std.time.ns_per_s) };
            }
            var fds = [_]p.PollFd{.{ .fd = self.fd, .events = p.POLLIN }};
            const ready = api.ppoll(&fds, if (until == null) null else &remaining);
            if (ready == p.negErrno(.EINTR)) continue;
            if (ready == 0) return null;
            if (ready < 0 or fds[0].revents & p.POLLIN == 0) return error.PollFailed;
        }
        var bytes: []const u8 = self.storage[self.at..self.end];
        const result = try n.next(&bytes);
        self.at = self.end - bytes.len;
        return result;
    }
};

const names = [_]struct { bit: u32, label: []const u8 }{
    .{ .bit = n.IN_ACCESS, .label = "access" },
    .{ .bit = n.IN_MODIFY, .label = "modify" },
    .{ .bit = n.IN_ATTRIB, .label = "attrib" },
    .{ .bit = n.IN_CLOSE_WRITE, .label = "close_write" },
    .{ .bit = n.IN_CLOSE_NOWRITE, .label = "close_nowrite" },
    .{ .bit = n.IN_OPEN, .label = "open" },
    .{ .bit = n.IN_MOVED_FROM, .label = "moved_from" },
    .{ .bit = n.IN_MOVED_TO, .label = "moved_to" },
    .{ .bit = n.IN_CREATE, .label = "create" },
    .{ .bit = n.IN_DELETE, .label = "delete" },
    .{ .bit = n.IN_DELETE_SELF, .label = "delete_self" },
    .{ .bit = n.IN_MOVE_SELF, .label = "move_self" },
    .{ .bit = n.IN_ISDIR, .label = "isdir" },
    .{ .bit = n.IN_IGNORED, .label = "ignored" },
    .{ .bit = n.IN_UNMOUNT, .label = "unmount" },
    .{ .bit = n.IN_Q_OVERFLOW, .label = "overflow" },
};

/// Decode a comma-separated list of requestable events. A composite
/// close or move matches either half. Result-only flags are rejected.
pub fn parseMask(text: []const u8) error{InvalidEvent}!u32 {
    var mask: u32 = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "all")) {
            mask |= n.IN_ALL_EVENTS;
        } else if (std.ascii.eqlIgnoreCase(part, "close")) {
            mask |= n.IN_CLOSE;
        } else if (std.ascii.eqlIgnoreCase(part, "move")) {
            mask |= n.IN_MOVE;
        } else {
            for (names) |item| {
                if (item.bit & n.IN_ALL_EVENTS != 0 and std.ascii.eqlIgnoreCase(part, item.label)) {
                    mask |= item.bit;
                    break;
                }
            } else return error.InvalidEvent;
        }
    }
    return mask;
}

/// Render event names and directory markers in a stable order.
pub fn writeMask(w: *std.Io.Writer, mask: u32) !void {
    var pending = mask;
    for (names) |item| {
        if (pending & item.bit == 0) continue;
        if (pending != mask) try w.writeByte(',');
        try w.writeAll(item.label);
        pending &= ~item.bit;
    }
    if (pending != 0 or mask == 0) {
        if (pending != mask) try w.writeByte(',');
        try w.print("0x{x}", .{pending});
    }
}

test "watch masks round trip event names and reject output flags" {
    const t = std.testing;
    try t.expectEqual(n.IN_MOVE | n.IN_CLOSE | n.IN_CREATE, try parseMask("create,MOVE,close"));
    try t.expectEqual(n.IN_ALL_EVENTS, try parseMask("all"));
    for ([_][]const u8{ "", "open,,move", "delete,", "isdir", "ignored", "overflow", "watch" }) |bad| {
        try t.expectError(error.InvalidEvent, parseMask(bad));
    }
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try writeMask(&out, n.IN_ALL_EVENTS);
    try t.expectEqual(n.IN_ALL_EVENTS, try parseMask(out.buffered()));
    out = .fixed(&buf);
    try writeMask(&out, n.IN_MOVED_TO | n.IN_ISDIR | 0x1000);
    try t.expectEqualStrings("moved_to,isdir,0x1000", out.buffered());
    out = .fixed(&buf);
    try writeMask(&out, n.IN_Q_OVERFLOW);
    try t.expectEqualStrings("overflow", out.buffered());
}
