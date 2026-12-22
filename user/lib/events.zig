//! Userspace helpers for Linux event descriptors. A single thread owns
//! each wait set and its registration cache. Watched files stay owned by
//! the caller, who removes them before closing or replacing their numbers.

const std = @import("std");
const api = @import("posix.zig");
const p = @import("cater_abi").posix;

fn now() !u64 {
    var t: p.Timespec = .{};
    if (api.clockGettime(p.CLOCK_MONOTONIC, &t) != 0 or t.tv_sec < 0 or t.tv_nsec < 0) return error.ClockFailed;
    return @as(u64, @intCast(t.tv_sec)) *| std.time.ns_per_s +| @as(u64, @intCast(t.tv_nsec));
}

/// Monotonic timeout shared by nonblocking readers. Retrying an
/// interrupted poll or a competing read does not extend its deadline.
pub const Deadline = struct {
    until: ?u64,

    /// A null interval waits indefinitely. Zero never waits.
    pub fn init(timeout_ns: ?u64) !Deadline {
        return .{ .until = if (timeout_ns) |ns| if (ns == 0) 0 else try now() +| ns else null };
    }

    /// Wait for a change on any descriptor. Callers inspect revents.
    pub fn wait(self: Deadline, fds: []p.PollFd) !bool {
        while (true) {
            var remaining: p.Timespec = .{};
            if (self.until) |deadline| {
                if (deadline == 0) return false;
                const left = deadline -| try now();
                if (left == 0) return false;
                remaining = .{ .tv_sec = @intCast(left / std.time.ns_per_s), .tv_nsec = @intCast(left % std.time.ns_per_s) };
            }
            const ready = api.ppoll(fds, if (self.until == null) null else &remaining);
            if (ready == p.negErrno(.EINTR)) continue;
            if (ready < 0) return error.PollFailed;
            return ready != 0;
        }
    }
};

/// Add a 64-bit value to an eventfd. Report zero on a complete write.
pub fn signal(fd: i32, value: u64) i64 {
    const n = api.write(fd, std.mem.asBytes(&value));
    return if (n < 0) n else if (n == 8) 0 else p.negErrno(.EIO);
}

/// Read a counter, a semaphore unit or a count of expired timer intervals.
pub fn read(fd: i32, value: *u64) i64 {
    const n = api.read(fd, std.mem.asBytes(value));
    return if (n < 0) n else if (n == 8) 0 else p.negErrno(.EIO);
}

/// Consume pending signal records. Return a record count or negative errno.
pub fn readSignals(fd: i32, records: []p.SignalFdInfo) i64 {
    const rc = api.read(fd, std.mem.sliceAsBytes(records));
    if (rc < 0) return rc;
    const stride = @sizeOf(p.SignalFdInfo);
    return if (@rem(rc, stride) == 0) @divTrunc(rc, stride) else p.negErrno(.EIO);
}

/// Cache level-triggered registrations by slot for a fixed-size loop.
/// Each nonnegative descriptor must occur in at most one slot.
pub fn WaitSet(comptime capacity: usize) type {
    if (capacity == 0 or capacity > 64) @compileError("wait set capacity must be between 1 and 64");
    return struct {
        fd: i32,
        registered: [capacity]p.PollFd = @splat(.{}),

        const Self = @This();

        /// Create an empty set that does not survive exec.
        pub fn init() error{OpenFailed}!Self {
            const fd = api.epollCreate1(p.O_CLOEXEC);
            if (fd < 0) return error.OpenFailed;
            return .{ .fd = @intCast(fd) };
        }

        /// Release all registrations without closing the watched files.
        pub fn deinit(self: *Self) void {
            _ = api.close(self.fd);
            self.* = undefined;
        }

        /// Stop watching the old description before its fd can be reused.
        pub fn remove(self: *Self, slot: usize) i64 {
            const item = &self.registered[slot];
            if (item.fd < 0) return 0;
            const rc = api.epollCtl(self.fd, p.EPOLL_CTL_DEL, item.fd, null);
            if (rc == 0) item.* = .{};
            return rc;
        }

        /// Update changed interests and collect readiness by original slot.
        /// A redirected regular file uses poll's immediate file semantics.
        pub fn wait(self: *Self, items: *[capacity]p.PollFd, timeout_ms: i32) i64 {
            for (items, self.registered, 0..) |*item, old, i| {
                item.revents = 0;
                if (old.fd >= 0 and old.fd != item.fd) {
                    const rc = self.remove(i);
                    if (rc < 0) return rc;
                }
            }
            for (items, &self.registered, 0..) |item, *old, i| {
                if (item.fd < 0 or (item.fd == old.fd and item.events == old.events)) continue;
                const op = if (old.fd < 0) p.EPOLL_CTL_ADD else p.EPOLL_CTL_MOD;
                const rc = api.epollCtl(self.fd, op, item.fd, &.{ .events = item.events, .data = i });
                if (rc == p.negErrno(.EPERM)) return api.poll(items, timeout_ms);
                if (rc < 0) return rc;
                old.* = item;
            }
            var output: [capacity]p.EpollEvent = undefined;
            const n = api.epollWait(self.fd, &output, timeout_ms);
            if (n <= 0) return n;
            for (output[0..@intCast(n)]) |event| {
                if (event.data >= capacity) return p.negErrno(.EIO);
                items[event.data].revents = @truncate(event.events);
            }
            return n;
        }
    };
}
