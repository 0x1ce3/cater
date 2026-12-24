//! Layer 3 procfs namespace. Keys contain only stable numeric identities.
//! Parsing and inode assignment need no locks or process references.

const std = @import("std");
const v = @import("../vfs/vnode.zig");

/// A static name or the role of a numbered entry.
pub const Kind = enum(u8) {
    root,
    self_link,
    thread_self,
    process,
    task,
    thread,
    comm,
    cmdline,
    stat,
    statm,
    status,
    limits,
    exe,
    cwd,
    fd,
    fdinfo,
    descriptor,
    descriptor_info,
    system_stat,
    meminfo,
    uptime,
    loadavg,
    interrupts,
    cpuinfo,
    version,
    net,
    dev,
    route,
    arp,
    if_inet6,
    ipv6_route,
    locks,
    kmsg,

    /// Supply directory types even when a target disappears later.
    pub fn typeOf(self: Kind) v.NodeKind {
        return switch (self) {
            .root, .process, .task, .thread, .fd, .fdinfo, .net => .directory,
            .self_link, .thread_self, .exe, .cwd, .descriptor => .symlink,
            else => .file,
        };
    }

    const details = [_]Kind{ .comm, .cmdline, .stat, .statm, .status, .limits, .exe, .cwd, .fd, .fdinfo, .net };
    const process_files = details ++ [_]Kind{.task};

    /// Static names precede the dynamic directory snapshot.
    pub fn fixed(self: Kind) []const Kind {
        return switch (self) {
            .root => &.{ .self_link, .thread_self, .system_stat, .meminfo, .uptime, .loadavg, .interrupts, .cpuinfo, .locks, .kmsg, .version, .net },
            .net => &.{ .dev, .route, .arp, .if_inet6, .ipv6_route },
            .process => &process_files,
            .thread => &details,
            else => &.{},
        };
    }

    fn label(self: Kind) []const u8 {
        return switch (self) {
            .system_stat => "stat",
            .self_link => "self",
            .thread_self => "thread-self",
            else => @tagName(self),
        };
    }
};

/// One name in the shared PID namespace. TID zero selects process totals.
pub fn KeyFor(comptime max_fds: usize) type {
    if (max_fds > 256) @compileError("procfs inode numbers reserve eight bits per descriptor");
    return struct {
        const Self = @This();
        kind: Kind = .root,
        pid: u32 = 0,
        tid: u32 = 0,
        fd: u8 = 0,

        /// Separate process and leader views, including their children. The
        /// high bit keeps these synthetic numbers apart from ordinary inodes.
        pub fn inode(self: Self) u64 {
            const owner = if (self.tid == 0) self.pid else self.tid;
            return (@as(u64, 1) << 63) | (@as(u64, owner) << 17) |
                (@as(u64, @intFromBool(self.tid != 0)) << 16) |
                (@as(u64, self.fd) << 8) | @backingInt(self.kind);
        }

        /// Preserve identity when descending to a static child.
        pub fn child(self: Self, kind: Kind) Self {
            return .{ .kind = kind, .pid = self.pid, .tid = self.tid };
        }

        /// Reconstruct the canonical parent without retaining process objects.
        pub fn parent(self: Self) ?Self {
            const owner: Kind = if (self.tid == 0) .process else .thread;
            return switch (self.kind) {
                .root => null,
                .process, .self_link, .thread_self, .system_stat, .meminfo, .uptime, .loadavg, .interrupts, .cpuinfo, .locks, .kmsg, .version => .{},
                .thread => .{ .kind = .task, .pid = self.pid },
                .net => if (self.pid == 0) .{} else self.child(owner),
                .dev, .route, .arp, .if_inet6, .ipv6_route => self.child(.net),
                .descriptor => self.child(.fd),
                .descriptor_info => self.child(.fdinfo),
                else => self.child(owner),
            };
        }

        /// Build a dynamic child after validating the numeric component.
        pub fn member(self: Self, number: u32) ?Self {
            return switch (self.kind) {
                .root => if (number != 0) .{ .kind = .process, .pid = number } else null,
                .task => if (number != 0) .{ .kind = .thread, .pid = self.pid, .tid = number } else null,
                .fd, .fdinfo => if (number < max_fds) .{
                    .kind = if (self.kind == .fd) .descriptor else .descriptor_info,
                    .pid = self.pid,
                    .tid = self.tid,
                    .fd = @intCast(number),
                } else null,
                else => null,
            };
        }

        /// Accept canonical decimal names and descriptor zero.
        pub fn lookup(self: Self, name: []const u8) ?Self {
            for (self.kind.fixed()) |kind|
                if (std.mem.eql(u8, name, kind.label())) return self.child(kind);
            if (name.len == 0 or name.len > 10 or (name.len > 1 and name[0] == '0')) return null;
            for (name) |c| if (!std.ascii.isDigit(c)) return null;
            return self.member(std.fmt.parseInt(u32, name, 10) catch return null);
        }

        /// Encode one entry for getdents and reverse walks.
        pub fn entry(self: Self) v.DirEntry {
            var buf: [10]u8 = undefined;
            const id: ?u32 = switch (self.kind) {
                .process => self.pid,
                .thread => self.tid,
                .descriptor, .descriptor_info => self.fd,
                else => null,
            };
            const name = if (id) |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable else self.kind.label();
            return v.DirEntry.init(self.inode(), self.kind.typeOf(), name);
        }
    };
}
test "descriptor keys follow the mounted table capacity" {
    const dir = KeyFor(4){ .kind = .fdinfo, .pid = 1 };
    try std.testing.expectEqual(3, dir.lookup("3").?.fd);
    try std.testing.expect(dir.lookup("4") == null);
}

test "procfs components reject aliases, signs, overflow and invalid directories" {
    const t = std.testing;
    const max_fds = 64;
    const Key = KeyFor(max_fds);
    const root = Key{};
    try t.expectEqual(Kind.self_link, root.lookup("self").?.kind);
    try t.expectEqual(Kind.thread_self, root.lookup("thread-self").?.kind);
    for ([_][]const u8{ "", "0", "-1", "+1", "01", "0x12", "1_0", "4294967296", "fd", "comm" }) |bad|
        try t.expect(root.lookup(bad) == null);
    const pid = root.lookup("4294967295").?;
    try t.expect(pid.lookup("task").?.lookup("0") == null);
    const task = pid.lookup("task").?.lookup("31").?;
    try t.expect(task.lookup("task") == null);
    const dir = task.lookup("fd").?;
    try t.expect(dir.lookup("64") == null and dir.lookup("00") == null);
    try t.expectEqual(0, dir.lookup("0").?.fd);
    try t.expectEqual(task.pid, dir.lookup("63").?.pid);
    try t.expectEqual(task.tid, dir.lookup("63").?.tid);
}

test "procfs directory names round trip without inode collisions" {
    const t = std.testing;
    const max_fds = 64;
    const Key = KeyFor(max_fds);
    const root = Key{};
    const pid = root.lookup("1").?;
    const leader = pid.lookup("task").?.lookup("1").?;
    const worker = pid.lookup("task").?.lookup("2").?;
    var seen = std.AutoHashMapUnmanaged(u64, void).empty;
    defer seen.deinit(t.allocator);
    const owners = [_]Key{ root, pid, leader, worker };
    const networks = [_]Key{ root.child(.net), pid.child(.net), leader.child(.net), worker.child(.net) };
    for (owners ++ networks) |dir| {
        for (dir.kind.fixed()) |kind| {
            const expected = dir.child(kind);
            const de = expected.entry();
            try t.expectEqualDeep(expected, dir.lookup(de.name()).?);
            try t.expectEqualDeep(dir, expected.parent().?);
            try t.expect(!(try seen.getOrPut(t.allocator, de.ino)).found_existing);
            if (kind != .fd and kind != .fdinfo) continue;
            for (0..max_fds) |fd| {
                const item = expected.member(@intCast(fd)).?.entry();
                try t.expectEqual(item.ino, expected.lookup(item.name()).?.inode());
                try t.expect(!(try seen.getOrPut(t.allocator, item.ino)).found_existing);
            }
        }
    }
}
