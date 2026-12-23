//! Userspace numeric mode updates. Check the mode before changing any
//! path. Each operand is resolved independently by the kernel.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.writeAll(2, "usage: chmod OCTAL PATH...\n");
    return 2;
}

/// Update permissions on every named target, reporting individual errors.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len < 3 or args[1].len == 0 or args[1].len > 4) return usage();
    for (args[1]) |ch| if (ch < '0' or ch > '7') return usage();
    const mode = std.fmt.parseInt(u32, args[1], 8) catch return usage();
    var status: u8 = 0;
    for (args[2..]) |name| {
        const rc = cater.posix.fchmodat(p.AT_FDCWD, name.ptr, mode, 0);
        if (rc == 0) continue;
        const reason: []const u8 = switch (rc) {
            p.negErrno(.ENOENT) => "no such file",
            p.negErrno(.EROFS) => "read-only filesystem",
            p.negErrno(.EOPNOTSUPP) => "modes unsupported on this filesystem",
            p.negErrno(.EACCES) => "permission denied",
            else => "cannot set mode",
        };
        cater.io.eprint("chmod: {s}: {s} ({d})\n", .{ name, reason, rc });
        status = 1;
    }
    return status;
}
