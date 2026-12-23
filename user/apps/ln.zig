//! Userspace link creation. Retain the destination directory during
//! replacement so a failed source lookup never removes a live name.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;

fn usage() u8 {
    cater.io.writeAll(2, "usage: ln [-sfT] [-L|-P] [--] TARGET LINK\n");
    return 2;
}

/// Follow a directory operand unless -T selects its entry explicitly.
pub fn main(args: []const [:0]const u8) u8 {
    var sym = false;
    var follow = false;
    var replace = false;
    var literal = false;
    var rest = args[1..];
    while (rest.len != 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const flags = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, flags, "--")) break;
        if (flags.len == 1) return usage();
        for (flags[1..]) |f| switch (f) {
            's' => sym = true,
            'f' => replace = true,
            'L' => follow = true,
            'P' => follow = false,
            'T' => literal = true,
            else => return usage(),
        };
    }
    if (rest.len != 2 or rest[0].len == 0 or rest[1].len == 0) return usage();
    const old = rest[0];
    const name = rest[1];
    const target: cater.links.Target = if (sym) .{ .symbolic = old } else .{ .hard = .{ .dir = p.AT_FDCWD, .path = old, .follow = follow } };
    var st: p.Stat = undefined;
    const into = !literal and api.fstatat(p.AT_FDCWD, name.ptr, &st, 0) == 0 and st.st_mode & p.S_IFMT == p.S_IFDIR;
    const rc = blk: {
        if (!into and !replace) break :blk if (sym) api.symlinkat(old.ptr, p.AT_FDCWD, name.ptr) else api.linkat(p.AT_FDCWD, old.ptr, p.AT_FDCWD, name.ptr, if (follow) p.AT_SYMLINK_FOLLOW else 0);
        if (!into and name[name.len - 1] == '/') break :blk p.negErrno(.ENOTDIR);
        const leaf = cater.directory.basename(if (into) old else name);
        var dirbuf: [256]u8 = undefined;
        var leafbuf: [129]u8 = undefined;
        const prefix = if (into) name else if (std.mem.lastIndexOfScalar(u8, name, '/')) |i| name[0 .. i + 1] else ".";
        const parent = std.fmt.bufPrintSentinel(&dirbuf, "{s}", .{prefix}, 0) catch break :blk p.negErrno(.ENAMETOOLONG);
        const entry = std.fmt.bufPrintSentinel(&leafbuf, "{s}", .{leaf}, 0) catch break :blk p.negErrno(.ENAMETOOLONG);
        const fd = api.open(parent.ptr, p.O_RDONLY | p.O_DIRECTORY, 0);
        if (fd < 0) break :blk fd;
        defer _ = api.close(@intCast(fd));
        break :blk cater.links.install(target, @intCast(fd), entry, replace);
    };
    if (rc == 0) return 0;
    const reason: []const u8 = switch (rc) {
        p.negErrno(.EEXIST) => "destination exists",
        p.negErrno(.ENOTDIR) => "not a directory",
        p.negErrno(.EISDIR) => "cannot replace a directory",
        p.negErrno(.ELOOP) => "too many symbolic links",
        p.negErrno(.EROFS) => "read-only filesystem",
        p.negErrno(.EXDEV) => "cross-device link",
        p.negErrno(.EPERM) => "cannot link a directory",
        p.negErrno(.ENOENT) => "missing file or directory",
        p.negErrno(.EACCES) => "permission denied",
        p.negErrno(.EOPNOTSUPP) => "links unsupported on this filesystem",
        else => "cannot create link",
    };
    cater.io.eprint("ln: {s}: {s} ({d})\n", .{ name, reason, rc });
    return 1;
}
