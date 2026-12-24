//! Userspace readlink command. Print the stored link text without
//! following its final component or assuming it is NUL-terminated.

const cater = @import("cater");
const p = cater.abi.posix;

/// Report even a dangling link if its parent can be resolved.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 2) {
        cater.io.writeAll(2, "usage: readlink PATH\n");
        return 2;
    }
    var bytes: [4096]u8 = undefined;
    const n = cater.posix.readlinkat(p.AT_FDCWD, args[1].ptr, &bytes);
    if (n < 0) {
        cater.io.eprint("readlink: {s}: cannot read link ({d})\n", .{ args[1], n });
        return 1;
    }
    cater.io.writeFully(1, bytes[0..@intCast(n)]) catch return 1;
    cater.io.writeFully(1, "\n") catch return 1;
    return 0;
}
