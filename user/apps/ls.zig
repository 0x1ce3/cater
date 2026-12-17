//! Standalone `/bin/ls` U-mode directory listing utility (`getdents64`).

const std = @import("std");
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

    var buf: [2048]u8 = undefined;
    while (true) {
        const n_rc = cater.posix.getdents64(fd, &buf);
        if (n_rc < 0) {
            cater.io.eprint("ls: getdents64 failed ({d})\n", .{n_rc});
            return 1;
        }
        if (n_rc == 0) break;

        const total: usize = @intCast(n_rc);
        var off: usize = 0;
        while (off + @sizeOf(posix.Dirent64Header) <= total) {
            const hdr = std.mem.bytesToValue(
                posix.Dirent64Header,
                buf[off .. off + @sizeOf(posix.Dirent64Header)],
            );
            if (hdr.d_reclen == 0 or off + hdr.d_reclen > total) break;

            const name_start = off + @sizeOf(posix.Dirent64Header);
            const name_raw = buf[name_start .. off + hdr.d_reclen];
            const nul_pos = std.mem.indexOfScalar(u8, name_raw, 0) orelse name_raw.len;
            const entry_name = name_raw[0..nul_pos];

            const kind_ch: u8 = switch (hdr.d_type) {
                posix.DT_DIR => 'd',
                posix.DT_CHR => 'c',
                posix.DT_FIFO => 'p',
                posix.DT_REG => '-',
                else => '?',
            };
            cater.io.print("{c} {s}\n", .{ kind_ch, entry_name });
            off += hdr.d_reclen;
        }
    }
    return 0;
}
