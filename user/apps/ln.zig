//! Userspace link creation. The kernel resolves both operands in one
//! request and refuses replacement of an existing destination.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const usage = "usage: ln [-s|-L] TARGET LINK\n";

/// Default to hard-linking the final inode. -L follows a source symlink.
pub fn main(args: []const [:0]const u8) u8 {
    const sym = args.len == 4 and std.mem.eql(u8, args[1], "-s");
    const follow = args.len == 4 and std.mem.eql(u8, args[1], "-L");
    if (!sym and !follow and (args.len != 3 or std.mem.startsWith(u8, args[1], "-"))) {
        cater.io.writeAll(2, usage);
        return 2;
    }
    const old = args[args.len - 2];
    const name = args[args.len - 1];
    const rc = if (sym)
        cater.posix.symlinkat(old.ptr, p.AT_FDCWD, name.ptr)
    else
        cater.posix.linkat(p.AT_FDCWD, old.ptr, p.AT_FDCWD, name.ptr, if (follow) p.AT_SYMLINK_FOLLOW else 0);
    if (rc == 0) return 0;
    const reason: []const u8 = switch (rc) {
        p.negErrno(.EEXIST) => "destination exists",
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
