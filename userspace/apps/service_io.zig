//! Userspace service configuration I/O. Only PID 1 publishes validated
//! files. A caller owns the supplied buffer until the next request.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const policy = @import("service_policy.zig");

/// Read one regular file, checking for an oversized suffix even after short reads.
pub fn read(path: [*:0]const u8, buf: *[policy.max_file + 1]u8) ![]const u8 {
    const opened = api.open(path, p.O_RDONLY | p.O_NONBLOCK | p.O_CLOEXEC, 0);
    if (opened == p.negErrno(.ENOENT)) return error.MissingConfiguration;
    if (opened < 0) return error.OpenConfiguration;
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    var stat: p.Stat = undefined;
    if (api.fstat(fd, &stat) != 0 or stat.st_mode & p.S_IFMT != p.S_IFREG) return error.ExpectedFile;
    var used: usize = 0;
    while (used < buf.len) {
        const n = api.read(fd, buf[used..]);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.ReadConfiguration;
        if (n == 0) return buf[0..used];
        used += @intCast(n);
    }
    return error.ConfigurationTooLarge;
}

/// Sync and close the staging inode before the data volume replaces the old name.
/// A stale file from an interrupted write belongs to the previous boot.
pub fn publish(bytes: []const u8, stamp: u64) !void {
    var path: [64]u8 = undefined;
    const temp = try std.fmt.bufPrintSentinel(&path, "/data/.services-{x}.tmp", .{stamp}, 0);
    const rc = api.open(temp.ptr, p.O_WRONLY | p.O_CREAT | p.O_EXCL | p.O_CLOEXEC, 0o600);
    if (rc < 0) return error.CreateConfiguration;
    errdefer _ = api.unlink(temp.ptr, 0);
    const fd: i32 = @intCast(rc);
    {
        defer _ = api.close(fd);
        try cater.io.writeFully(fd, bytes);
        if (api.fsync(fd) != 0) return error.SyncConfiguration;
    }
    if (api.rename(temp.ptr, policy.config_path) != 0) return error.ReplaceConfiguration;
}
