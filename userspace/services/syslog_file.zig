//! Userspace log destination. One foreground service owns the append
//! descriptor. Finish each record before rotation. Reopen on SIGHUP so
//! an external rotator can move the old inode without losing its tail.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;

/// A regular file or the inherited standard output.
pub const File = struct {
    name: [:0]const u8,
    limit: u64,
    copies: u8,
    fd: i32 = -1,

    /// Open or replace a destination only after verifying its type.
    pub fn reopen(self: *File) !void {
        if (std.mem.eql(u8, self.name, "-")) {
            self.fd = 1;
            return;
        }
        const fd = api.open(self.name.ptr, p.O_CREAT | p.O_WRONLY | p.O_APPEND | p.O_NOFOLLOW | p.O_CLOEXEC | p.O_NONBLOCK, 0o640);
        if (fd < 0) return error.OpenFailed;
        errdefer _ = api.close(@intCast(fd));
        var st: p.Stat = .{};
        if (api.fstat(@intCast(fd), &st) != 0 or st.st_mode & p.S_IFMT != p.S_IFREG) return error.NotFile;
        self.close();
        self.fd = @intCast(fd);
    }

    /// Keep inherited standard output open.
    pub fn close(self: *File) void {
        if (self.fd >= 0 and !std.mem.eql(u8, self.name, "-")) _ = api.close(self.fd);
        self.fd = -1;
    }

    fn rotate(self: *File) !void {
        if (self.copies == 0) {
            if (api.ftruncate(self.fd, 0) != 0) return error.TruncateFailed;
            return;
        }
        var st: p.Stat = .{};
        var cur: p.Stat = .{};
        if (api.fstat(self.fd, &st) != 0 or api.fstatat(p.AT_FDCWD, self.name.ptr, &cur, p.AT_SYMLINK_NOFOLLOW) != 0 or
            st.st_dev != cur.st_dev or st.st_ino != cur.st_ino) return error.PathChanged;
        var from: [4096]u8 = undefined;
        var to: [4096]u8 = undefined;
        var i = self.copies;
        while (i > 0) {
            i -= 1;
            const dst = try std.fmt.bufPrintSentinel(&to, "{s}.{d}", .{ self.name, i }, 0);
            const src = if (i == 0) self.name else try std.fmt.bufPrintSentinel(&from, "{s}.{d}", .{ self.name, i - 1 }, 0);
            const rc = api.rename(src.ptr, dst.ptr);
            if (rc < 0 and (i == 0 or rc != p.negErrno(.ENOENT))) return error.RotateFailed;
        }
        try self.reopen();
    }

    /// Keep an oversize record intact in an otherwise empty file.
    pub fn write(self: *File, record: []const u8) !void {
        if (self.limit != 0 and !std.mem.eql(u8, self.name, "-")) {
            var st: p.Stat = .{};
            if (api.fstat(self.fd, &st) != 0 or st.st_size < 0) return error.StatFailed;
            if (st.st_size > 0 and @as(u64, @intCast(st.st_size)) +| record.len > self.limit) try self.rotate();
        }
        try cater.io.writeFully(self.fd, record);
    }
};
