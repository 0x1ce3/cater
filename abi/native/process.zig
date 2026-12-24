//! Cater Native ABI process and thread snapshots. Records own their
//! display bytes and retain no references to live kernel objects.

const std = @import("std");

/// Maximum number of process records in a single snapshot.
pub const process_capacity = 64;

/// Lifecycle states observable by the userspace process monitor.
pub const ProcessState = enum(u8) { running, stopped, zombie };

/// Maximum live tasks returned by one process query.
pub const thread_capacity = 64;

/// Scheduler states visible in a live task sample.
pub const ThreadState = enum(u8) { ready, running, blocked, sleeping, waiting_io, exiting };

/// Stable task identity, last assigned CPU, allowed mask and scheduling
/// counters. A sleeping task can await migration to its new allowed set.
pub const ThreadInfo = extern struct {
    pid: u32,
    tid: u32,
    cpu: u32,
    state: ThreadState,
    policy: u8,
    nice: i8,
    reset_on_fork: u8,
    allowed: u64,
    migrations: u64,
    user_us: u64,
    system_us: u64,
    voluntary: u64,
    involuntary: u64,
};

test "one process fits in a page of fixed-size thread records" {
    try std.testing.expectEqual(64, @sizeOf(ThreadInfo));
    try std.testing.expectEqual(13, @offsetOf(ThreadInfo, "policy"));
    try std.testing.expectEqual(14, @offsetOf(ThreadInfo, "nice"));
    try std.testing.expectEqual(16, @offsetOf(ThreadInfo, "allowed"));
    try std.testing.expectEqual(4096, thread_capacity * @sizeOf(ThreadInfo));
}

/// Process memory in bytes. Mapping totals describe one image, while the
/// peak is the largest resident count across successful exec operations.
pub const ProcessMemory = extern struct {
    mapped: u64 = 0,
    resident: u64 = 0,
    data: u64 = 0,
    stack: u64 = 0,
    peak_resident: u64 = 0,
};

test "process memory is five 64-bit byte counts independent of process list layout" {
    try std.testing.expectEqual(40, @sizeOf(ProcessMemory));
    try std.testing.expectEqual(32, @offsetOf(ProcessMemory, "peak_resident"));
    try std.testing.expectEqual(0, (ProcessMemory{}).mapped);
}

/// Fixed-size public process record. The name contains only the basename,
/// with no pointers, arguments or residual bytes from earlier images.
pub const ProcessInfo = extern struct {
    pid: u32,
    ppid: u32,
    pgid: u32,
    sid: u32,
    threads: u16,
    state: ProcessState,
    name_len: u8,
    name: [32]u8 = @splat(0),

    /// Replace terminal controls in executable names before display.
    pub fn displayName(self: *const ProcessInfo, buf: *[32]u8) []const u8 {
        const n = @min(self.name_len, self.name.len);
        for (buf[0..n], self.name[0..n]) |*out, byte|
            out.* = if (std.ascii.isPrint(byte)) byte else '?';
        return buf[0..n];
    }
};

test "process snapshots have stable offsets and safe terminal names" {
    const t = std.testing;
    try t.expectEqual(52, @sizeOf(ProcessInfo));
    try t.expectEqual(20, @offsetOf(ProcessInfo, "name"));
    var info = ProcessInfo{ .pid = 2, .ppid = 1, .pgid = 2, .sid = 1, .threads = 1, .state = .running, .name_len = 4 };
    @memcpy(info.name[0..4], "a\x1b\nb");
    var name: [32]u8 = undefined;
    try t.expectEqualStrings("a??b", info.displayName(&name));
    info.name_len = 255;
    try t.expectEqual(32, info.displayName(&name).len);
}
