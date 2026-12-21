//! Standalone `/bin/ls` U-mode directory listing utility using a private directory cursor.

const cater = @import("cater");
const posix = cater.abi.posix;

/// Lists entries in `args[1]` (or the current working directory `.`).
pub fn main(args: []const [:0]const u8) u8 {
    const target: [:0]const u8 = if (args.len > 1) args[1] else ".";
    const fd_rc = cater.posix.open(target.ptr, posix.O_RDONLY | posix.O_DIRECTORY, 0);
    if (fd_rc < 0) {
        cater.io.eprint("ls: cannot open '{s}' ({d})\n", .{ target, fd_rc });
        return 1;
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = cater.posix.close(fd);

    var iter: cater.directory.Iterator = .{};
    while (iter.next(fd) catch |err| {
        cater.io.eprint("ls: {s}: {s}\n", .{ target, @errorName(err) });
        return 1;
    }) |entry| {
        const kind_ch: u8 = switch (entry.kind) {
            posix.DT_DIR => 'd',
            posix.DT_CHR => 'c',
            posix.DT_FIFO => 'p',
            posix.DT_SOCK => 's',
            posix.DT_LNK => 'l',
            posix.DT_REG => '-',
            else => '?',
        };
        cater.io.print("{c} {s}\n", .{ kind_ch, entry.name });
    }
    return 0;
}
