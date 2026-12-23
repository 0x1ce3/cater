//! Userspace link installation. Callers retain the destination directory.
//! Replacement creates a private name before changing the visible entry.

const std = @import("std");
const p = @import("cater_abi").posix;
const api = @import("posix.zig");

/// The symbolic target is stored literally. A hard target is looked up
/// relative to the provided descriptor with optional final-link following.
pub const Target = union(enum) {
    symbolic: [:0]const u8,
    hard: struct { dir: i32, path: [:0]const u8, follow: bool },

    fn create(self: Target, dir: i32, name: [*:0]const u8) i64 {
        return switch (self) {
            .symbolic => |text| api.symlinkat(text.ptr, dir, name),
            .hard => |src| api.linkat(src.dir, src.path.ptr, dir, name, if (src.follow) p.AT_SYMLINK_FOLLOW else 0),
        };
    }
};

/// Install a single name. A failed link or rename keeps the existing
/// destination available. Return Linux-style negative errors.
pub fn install(target: Target, dir: i32, name: [:0]const u8, replace: bool) i64 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return p.negErrno(.EINVAL);
    const first = target.create(dir, name.ptr);
    if (first != p.negErrno(.EEXIST) or !replace) return first;
    for (0..64) |i| {
        var buf: [48]u8 = undefined;
        const temp = std.fmt.bufPrintSentinel(&buf, ".ln-{d}-{d}", .{ api.getpid(), i }, 0) catch unreachable;
        if (std.mem.eql(u8, temp, name)) continue;
        const rc = target.create(dir, temp.ptr);
        if (rc == p.negErrno(.EEXIST)) continue;
        if (rc < 0) return rc;
        // A same-inode rename leaves both entries intact. Remove only
        // the extra link that this call just created in that case.
        var a: p.Stat = undefined;
        var b: p.Stat = undefined;
        if (api.fstatat(dir, temp.ptr, &a, p.AT_SYMLINK_NOFOLLOW) == 0 and
            api.fstatat(dir, name.ptr, &b, p.AT_SYMLINK_NOFOLLOW) == 0 and a.st_ino == b.st_ino)
            return api.unlinkat(dir, temp.ptr, 0);
        const moved = api.renameat2(dir, temp.ptr, dir, name.ptr, 0);
        if (moved < 0) _ = api.unlinkat(dir, temp.ptr, 0);
        return moved;
    }
    return p.negErrno(.EEXIST);
}
