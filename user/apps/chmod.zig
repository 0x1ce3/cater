//! Userspace numeric and symbolic mode updates. Check the mode before changing any
//! path. Each operand is resolved independently by the kernel.

const modes = @import("file_mode.zig");
const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;

fn usage() u8 {
    cater.io.writeAll(2, "usage: chmod [--] MODE PATH...\n");
    return 2;
}

/// Update permissions on every named target, reporting individual errors.
pub fn main(args: []const [:0]const u8) u8 {
    const first: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "--")) 2 else 1;
    if (args.len < first + 2) return usage();
    const text = args[first];
    _ = modes.evaluate(text, 0, false, 0) catch return usage();
    // This program has a single thread and performs no creates in this interval.
    const mask: u32 = @intCast(cater.posix.umask(0));
    _ = cater.posix.umask(mask);
    var status: u8 = 0;
    for (args[first + 1 ..]) |name| {
        var st: p.Stat = undefined;
        const rc = blk: {
            const found = cater.posix.fstatat(p.AT_FDCWD, name.ptr, &st, 0);
            if (found < 0) break :blk found;
            const mode = modes.evaluate(text, st.st_mode, st.st_mode & p.S_IFMT == p.S_IFDIR, mask) catch return usage();
            break :blk cater.posix.fchmodat(p.AT_FDCWD, name.ptr, mode, 0);
        };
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
