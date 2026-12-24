//! Userspace file sizing tool. Validate arguments before opening a file,
//! then resize through the same descriptor even if its name changes.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const posix = cater.abi.posix;

fn fail(path: []const u8, rc: i64) u8 {
    const message: []const u8 = switch (rc) {
        posix.negErrno(.ENOSPC) => "no space left",
        posix.negErrno(.EISDIR) => "is a directory",
        posix.negErrno(.EROFS) => "read-only filesystem",
        posix.negErrno(.ENOENT) => "missing parent",
        posix.negErrno(.EBUSY) => "page in use, retry",
        posix.negErrno(.ENOMEM) => "out of memory",
        else => "cannot resize",
    };
    cater.io.eprint("truncate: {s}: {s} ({d})\n", .{ path, message, rc });
    return 1;
}

/// Set a file's exact byte length, creating an empty file if missing.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 4 or !std.mem.eql(u8, args[1], "-s")) {
        cater.io.eprint("usage: truncate -s bytes file\n", .{});
        return 2;
    }
    const size = std.fmt.parseInt(u32, args[2], 10) catch {
        cater.io.eprint("truncate: expected a nonnegative 32-bit byte count\n", .{});
        return 2;
    };
    const opened = api.open(args[3].ptr, posix.O_WRONLY | posix.O_CREAT, 0o644);
    if (opened < 0) return fail(args[3], opened);
    const fd: i32 = @intCast(opened);
    defer _ = api.close(fd);
    const rc = api.ftruncate(fd, size);
    if (rc < 0) return fail(args[3], rc);
    return 0;
}
