//! Userspace procfs helpers. Each read owns its descriptor and returns a
//! borrowed slice of caller storage. Independently opened files may differ
//! when a process exits, execs or replaces a descriptor.

const std = @import("std");
const p = @import("cater_abi").posix;
const api = @import("posix.zig");

fn failure(n: i64) error{ Missing, ReadFailed } {
    return if (n == p.negErrno(.ENOENT)) error.Missing else error.ReadFailed;
}

/// Read one whole procfs file including any embedded NULs. A full buffer
/// succeeds only when a final probe confirms EOF.
pub fn readFile(dir: i32, path: [*:0]const u8, storage: []u8) ![]const u8 {
    const fd: i32 = while (true) {
        const n = api.openat(dir, path, p.O_RDONLY | p.O_CLOEXEC, 0);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return failure(n);
        break @intCast(n);
    };
    defer _ = api.close(fd);
    var pos: usize = 0;
    var extra: [1]u8 = undefined;
    while (true) {
        const n = api.read(fd, if (pos < storage.len) storage[pos..] else &extra);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.ReadFailed;
        if (n == 0) return storage[0..pos];
        if (pos == storage.len) return error.BufferTooSmall;
        pos += @intCast(n);
    }
}

/// Reserve one spare byte so a potentially truncated target is never shown.
pub fn readLink(dir: i32, path: [*:0]const u8, storage: []u8) ![]const u8 {
    if (storage.len == 0) return error.BufferTooSmall;
    while (true) {
        const n = api.readlinkat(dir, path, storage);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return failure(n);
        if (n >= storage.len) return error.BufferTooSmall;
        return storage[0..@intCast(n)];
    }
}

/// File offset, octal status and descriptor flags, and target inode.
pub const Descriptor = struct {
    pos: u64,
    flags: u32,
    ino: u64,
    pipe_bytes: ?u64 = null,
    pipe_size: ?u64 = null,
    notify_bytes: ?u64 = null,
    watches: usize = 0,

    /// Decode the required fdinfo fields in any order. Additional fields
    /// such as Linux mount IDs do not change the interpretation.
    pub fn parse(bytes: []const u8) !Descriptor {
        var pos: ?u64 = null;
        var flags: ?u32 = null;
        var ino: ?u64 = null;
        var used: ?u64 = null;
        var capacity: ?u64 = null;
        var queued: ?u64 = null;
        var watches: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            const end = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRecord;
            const value = std.mem.trim(u8, line[end + 1 ..], " \t");
            const key = line[0..end];
            if (std.mem.eql(u8, key, "pos")) {
                if (pos != null) return error.InvalidRecord;
                pos = std.fmt.parseInt(u64, value, 10) catch return error.InvalidRecord;
            } else if (std.mem.eql(u8, key, "flags")) {
                if (flags != null) return error.InvalidRecord;
                flags = std.fmt.parseInt(u32, value, 8) catch return error.InvalidRecord;
            } else if (std.mem.eql(u8, key, "ino")) {
                if (ino != null) return error.InvalidRecord;
                ino = std.fmt.parseInt(u64, value, 10) catch return error.InvalidRecord;
            } else if (std.mem.eql(u8, key, "pipe-bytes")) {
                if (used != null) return error.InvalidRecord;
                used = std.fmt.parseInt(u64, value, 10) catch return error.InvalidRecord;
            } else if (std.mem.eql(u8, key, "inotify-bytes")) {
                if (queued != null) return error.InvalidRecord;
                queued = std.fmt.parseInt(u64, value, 10) catch return error.InvalidRecord;
            } else if (std.mem.eql(u8, key, "inotify wd")) {
                watches += 1;
            } else if (std.mem.eql(u8, key, "pipe-size")) {
                if (capacity != null) return error.InvalidRecord;
                capacity = std.fmt.parseInt(u64, value, 10) catch return error.InvalidRecord;
            }
        }
        if ((used == null) != (capacity == null) or (used orelse 0) > (capacity orelse 0)) return error.InvalidRecord;
        return .{
            .notify_bytes = queued,
            .watches = watches,
            .pipe_bytes = used,
            .pipe_size = capacity,
            .pos = pos orelse return error.InvalidRecord,
            .flags = flags orelse return error.InvalidRecord,
            .ino = ino orelse return error.InvalidRecord,
        };
    }
};

/// Fetch a single snapshot relative to a process's open fd directory.
pub fn descriptor(dir: i32, number: u32) !Descriptor {
    var path: [32]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "../fdinfo/{d}", .{number}, 0) catch unreachable;
    // Each of the 64 watches may add an inode and mask to the snapshot.
    var buf: [8192]u8 = undefined;
    return Descriptor.parse(try readFile(dir, name, &buf));
}
