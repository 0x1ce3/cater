//! Standalone `/bin/cat` U-mode utility.

const cater = @import("cater");

/// Concatenates specified file paths (or stdin when invoked with no arguments) to stdout.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len <= 1) {
        copyFd(0);
        return 0;
    }

    var status: u8 = 0;
    for (args[1..]) |path| {
        const fd_rc = cater.posix.open(path.ptr, cater.abi.posix.O_RDONLY, 0);
        if (fd_rc < 0) {
            cater.io.eprint("cat: {s}: open failed ({d})\n", .{ path, fd_rc });
            status = 1;
            continue;
        }
        const fd: i32 = @intCast(fd_rc);
        copyFd(fd);
        _ = cater.posix.close(fd);
    }
    return status;
}

fn copyFd(fd: i32) void {
    var buf: [512]u8 = undefined;
    while (true) {
        const n = cater.posix.read(fd, &buf);
        if (n < 0) {
            cater.io.eprint("cat: read failed ({d})\n", .{n});
            break;
        }
        if (n == 0) break;
        cater.io.writeAll(1, buf[0..@intCast(n)]);
    }
}
