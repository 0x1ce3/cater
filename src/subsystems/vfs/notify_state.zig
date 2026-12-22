//! Layer 3 inode watch sets and Linux event queues. The caller serializes
//! all operations. One claimed record may span unlocked usercopy. A failed
//! copy releases that claim without changing the head or queued byte count.

const std = @import("std");
const n = @import("../../abi/inotify.zig");

/// Longest component supported by an event. Paths are never stored here.
pub const name_limit = 255;
/// Maximum contiguous wire record including a padded component.
pub const max_record = @sizeOf(n.Header) + name_limit + 1;
/// Stored by the filesystem owner. Access uses the notification lock
/// after publication. A retained vnode pins this storage across user I/O.
/// Use a private name so neither close nor access needs a filesystem lock.
pub const Target = struct {
    parent: u64 = 0,
    name_buf: [128]u8 = undefined,
    used: u8 = 0,
    unlinked: bool = false,

    /// One root or direct child identity. The VFS limits names to 128 bytes.
    pub fn bind(self: *Target, parent: u64, component: []const u8) void {
        std.debug.assert(component.len <= self.name_buf.len);
        self.parent = parent;
        self.used = @intCast(component.len);
        @memcpy(self.name_buf[0..component.len], component);
    }

    /// Borrow until the next rename.
    pub fn name(self: *const Target) []const u8 {
        return self.name_buf[0..self.used];
    }
};

/// Watch settings visible through fdinfo.
pub const Watch = struct {
    ino: u64,
    wd: i32,
    mask: u32,
};

/// Accept all defined Linux bits, including report flags used by BusyBox
/// inotifyd. Only the event subset and persistent options reach the watch.
pub fn validate(mask: u32) error{InvalidArgument}!void {
    const allowed = n.IN_ALL_EVENTS | n.IN_UNMOUNT | n.IN_Q_OVERFLOW | n.IN_IGNORED | n.IN_ISDIR |
        n.IN_ONLYDIR | n.IN_DONT_FOLLOW | n.IN_EXCL_UNLINK |
        n.IN_MASK_CREATE | n.IN_MASK_ADD | n.IN_ONESHOT;
    if (mask & ~allowed != 0 or mask == 0 or
        (mask & n.IN_MASK_CREATE != 0 and mask & n.IN_MASK_ADD != 0)) return error.InvalidArgument;
}

const Entry = struct {
    header: n.Header,
    name: [name_limit]u8 = undefined,
    used: u8 = 0,

    fn set(self: *Entry, wd: i32, mask: u32, cookie: u32, name: []const u8) void {
        self.header = .{ .wd = wd, .mask = mask, .cookie = cookie, .len = @intCast(n.nameSize(name.len)) };
        self.used = @intCast(name.len);
        @memcpy(self.name[0..name.len], name);
    }

    fn matches(self: *const Entry, wd: i32, mask: u32, cookie: u32, name: []const u8) bool {
        return self.header.wd == wd and self.header.mask == mask and self.header.cookie == cookie and
            std.mem.eql(u8, self.name[0..self.used], name);
    }

    fn size(self: *const Entry) usize {
        return @sizeOf(n.Header) + self.header.len;
    }

    fn encode(self: *const Entry, buf: []u8) void {
        const base: usize = @sizeOf(n.Header);
        @memcpy(buf[0..base], std.mem.asBytes(&self.header));
        @memcpy(buf[base..][0..self.used], self.name[0..self.used]);
        @memset(buf[base + self.used .. self.size()], 0);
    }
};

/// Bounded per-description queue with a reserved overflow marker. Only
/// numeric inode identities enter the table, so watches never block unlink.
pub fn State(comptime max_watches: usize, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        watches: [max_watches]Watch = undefined,
        watch_count: usize = 0,
        next_wd: i32 = 1,
        ring: [capacity + 1]Entry = undefined,
        head: usize = 0,
        count: usize = 0,
        bytes: usize = 0,
        overflow: bool = false,
        claimed: bool = false,

        /// Borrow the active records during a protected snapshot.
        pub fn active(self: *const Self) []const Watch {
            return self.watches[0..self.watch_count];
        }

        fn unused(self: *Self) i32 {
            while (true) {
                const wd = self.next_wd;
                self.next_wd = if (wd == std.math.maxInt(i32)) 1 else wd + 1;
                for (self.active()) |watch| {
                    if (watch.wd == wd) break;
                } else return wd;
            }
        }

        /// Add or update by inode. One description never has two names
        /// for the same watch, even if the path has changed.
        pub fn add(self: *Self, ino: u64, mask: u32) error{ InvalidArgument, AlreadyExists, NoSpace }!i32 {
            try validate(mask);
            const saved = mask & (n.IN_ALL_EVENTS | n.IN_ONESHOT | n.IN_EXCL_UNLINK);
            for (self.watches[0..self.watch_count]) |*w| {
                if (w.ino != ino) continue;
                if (mask & n.IN_MASK_CREATE != 0) return error.AlreadyExists;
                w.mask = if (mask & n.IN_MASK_ADD != 0) w.mask | saved else saved;
                return w.wd;
            }
            if (self.watch_count == max_watches) return error.NoSpace;
            const wd = self.unused();
            self.watches[self.watch_count] = .{ .ino = ino, .mask = saved, .wd = wd };
            self.watch_count += 1;
            return wd;
        }

        fn queue(self: *Self, wd: i32, mask: u32, cookie: u32, name: []const u8) void {
            const slots = self.ring.len;
            const tail = (self.head + self.count) % slots;
            if (self.count > @intFromBool(self.claimed) and
                self.ring[(tail + slots - 1) % slots].matches(wd, mask, cookie, name)) return;
            const next = &self.ring[tail];
            if (self.count >= capacity or name.len > name_limit) {
                if (self.overflow) return;
                self.overflow = true;
                next.set(-1, n.IN_Q_OVERFLOW, 0, "");
            } else {
                next.set(wd, mask, cookie, name);
            }
            self.bytes += next.size();
            self.count += 1;
        }

        fn ignore(self: *Self, index: usize) void {
            self.queue(self.watches[index].wd, n.IN_IGNORED, 0, "");
            self.watch_count -= 1;
            self.watches[index] = self.watches[self.watch_count];
        }

        /// Explicit removal queues IN_IGNORED behind older events.
        pub fn remove(self: *Self, wd: i32) error{InvalidArgument}!void {
            for (self.active(), 0..) |w, i| {
                if (w.wd == wd) return self.ignore(i);
            }
            return error.InvalidArgument;
        }

        /// Route one inode or parent event. Deletion retires a watch even
        /// when the consumer did not request a deletion event.
        pub fn emit(self: *Self, ino: u64, mask: u32, cookie: u32, name: []const u8, unlinked: bool) void {
            for (self.active(), 0..) |w, i| {
                if (w.ino != ino) continue;
                if (unlinked and w.mask & n.IN_EXCL_UNLINK != 0) return;
                const match = w.mask & mask & n.IN_ALL_EVENTS != 0;
                if (match) self.queue(w.wd, mask, cookie, name);
                if (mask & n.IN_DELETE_SELF != 0 or (match and w.mask & n.IN_ONESHOT != 0)) self.ignore(i);
                return;
            }
        }

        /// Reserve the next complete event. A competing reader may retry
        /// when the outstanding delivery finishes.
        pub fn claim(self: *Self, buf: []u8) error{InvalidArgument}!?usize {
            if (self.count == 0 or self.claimed) return null;
            const entry = &self.ring[self.head];
            if (buf.len < entry.size()) return error.InvalidArgument;
            entry.encode(buf);
            self.claimed = true;
            return entry.size();
        }

        /// Consume exactly one event after a successful copy.
        pub fn finish(self: *Self, accepted: bool) void {
            std.debug.assert(self.claimed);
            self.claimed = false;
            if (!accepted) return;
            const entry = &self.ring[self.head];
            if (entry.header.mask == n.IN_Q_OVERFLOW) self.overflow = false;
            self.bytes -= entry.size();
            self.count -= 1;
            self.head = (self.head + 1) % self.ring.len;
        }
    };
}

const t = std.testing;

fn take(state: anytype, wd: i32, mask: u32, cookie: u32, name: []const u8) !void {
    var buf: [max_record]u8 = @splat(0xab);
    const size = (try state.claim(&buf)).?;
    var bytes: []const u8 = buf[0..size];
    const e = (try n.next(&bytes)).?;
    try t.expectEqual(0, bytes.len);
    try t.expectEqual(wd, e.header.wd);
    try t.expectEqual(mask, e.header.mask);
    try t.expectEqual(cookie, e.header.cookie);
    try t.expectEqualStrings(name, e.name);
    state.finish(true);
}

test "watch masks update by inode and wrap around live descriptors" {
    var s: State(2, 4) = .{};
    try t.expectError(error.InvalidArgument, s.add(1, 0));
    try t.expectError(error.InvalidArgument, s.add(1, n.IN_OPEN | 0x1000));
    try t.expectError(error.InvalidArgument, s.add(1, n.IN_ALL_EVENTS | n.IN_MASK_ADD | n.IN_MASK_CREATE));
    const id = try s.add(3, n.IN_OPEN | n.IN_DONT_FOLLOW | n.IN_ONLYDIR | n.IN_IGNORED | n.IN_ISDIR);
    try t.expectEqual(1, id);
    try t.expectEqual(n.IN_OPEN, s.active()[0].mask);
    try t.expectError(error.AlreadyExists, s.add(3, n.IN_MASK_CREATE | n.IN_ACCESS));
    try t.expectEqual(id, try s.add(3, n.IN_MODIFY | n.IN_MASK_ADD));
    try t.expectEqual(n.IN_MODIFY | n.IN_OPEN, s.active()[0].mask);
    try t.expectEqual(id, try s.add(3, n.IN_ACCESS));
    try t.expectEqual(n.IN_ACCESS, s.active()[0].mask);
    s.next_wd = std.math.maxInt(i32);
    try t.expectEqual(std.math.maxInt(i32), try s.add(4, n.IN_MODIFY));
    try t.expectError(error.NoSpace, s.add(5, n.IN_CREATE));
    try s.remove(std.math.maxInt(i32));
    try t.expectEqual(2, try s.add(5, n.IN_CREATE));
    try take(&s, std.math.maxInt(i32), n.IN_IGNORED, 0, "");
    try t.expectError(error.InvalidArgument, s.remove(0));
}

test "oneshot removal follows a matching event even during failed delivery" {
    var s: State(3, 4) = .{};
    const id = try s.add(1, n.IN_ONESHOT | n.IN_CREATE);
    s.emit(1, n.IN_DELETE, 0, "test", false);
    try t.expectEqual(1, s.watch_count);
    s.emit(1, n.IN_CREATE | n.IN_ISDIR, 0, "test", false);
    try t.expectEqual(0, s.watch_count);
    try t.expectEqual(48, s.bytes);
    var buf: [32]u8 = undefined;
    try t.expectError(error.InvalidArgument, s.claim(buf[0..31]));
    try t.expectEqual(32, (try s.claim(&buf)).?);
    try t.expect(try s.claim(&buf) == null);
    s.finish(false);
    try t.expectEqual(48, s.bytes);
    try take(&s, id, n.IN_CREATE | n.IN_ISDIR, 0, "test");
    try take(&s, id, n.IN_IGNORED, 0, "");
    try t.expectEqual(0, s.bytes);
    try t.expectError(error.InvalidArgument, s.remove(id));
}

test "overflow is reported once until consumed and ring wrap preserves order" {
    var s: State(1, 2) = .{};
    const id = try s.add(9, n.IN_ALL_EVENTS);
    for (0..11) |_| {
        for (0..100) |_| s.emit(9, n.IN_MODIFY, 0, "same", false);
        s.emit(9, n.IN_MOVED_FROM, 99, "a", false);
        for (0..9) |_| s.emit(9, n.IN_MOVED_TO, 99, "b", false);
        try t.expectEqual(80, s.bytes);
        try take(&s, id, n.IN_MODIFY, 0, "same");
        try take(&s, id, n.IN_MOVED_FROM, 99, "a");
        s.emit(9, n.IN_ACCESS, 0, "", false);
        try take(&s, -1, n.IN_Q_OVERFLOW, 0, "");
        try take(&s, id, n.IN_ACCESS, 0, "");
        try t.expectEqual(0, s.bytes);
        try t.expect(!s.overflow);
    }
}

test "unlinked children, deleted inodes and the longest component" {
    var s: State(3, 6) = .{};
    const dir = try s.add(11, n.IN_ALL_EVENTS | n.IN_EXCL_UNLINK);
    const file = try s.add(12, n.IN_MODIFY);
    s.emit(11, n.IN_MODIFY, 0, "gone", true);
    s.emit(12, n.IN_DELETE_SELF, 0, "", false);
    const storage: [name_limit]u8 = @splat('z');
    const name = &storage;
    s.emit(11, n.IN_CREATE, 0, name, false);
    try take(&s, file, n.IN_IGNORED, 0, "");
    try take(&s, dir, n.IN_CREATE, 0, name);
    try t.expectEqual(1, s.watch_count);
    try t.expectEqual(0, s.bytes);
}
