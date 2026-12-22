//! Userspace byte-stream concatenation. Use pipe transfers when available
//! and keep retrying interrupted reads and short writes on other streams.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;

/// Concatenate files, treating a single dash as standard input.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len <= 1) return @intFromBool(!copyFd(0));
    var status: u8 = 0;
    for (args[1..]) |path| {
        const stdin = std.mem.eql(u8, path, "-");
        const rc = if (stdin) 0 else api.open(path.ptr, abi.O_RDONLY, 0);
        if (rc < 0) {
            cater.io.eprint("cat: {s}: open failed ({d})\n", .{ path, rc });
            status = 1;
            continue;
        }
        const fd: i32 = @intCast(rc);
        if (!copyFd(fd)) status = 1;
        if (!stdin) _ = api.close(fd);
    }
    return status;
}

fn copyFd(fd: i32) bool {
    var input: abi.Stat = undefined;
    var output: abi.Stat = undefined;
    if (api.fstat(fd, &input) != 0 or api.fstat(1, &output) != 0) {
        cater.io.eprint("cat: cannot stat input or output\n", .{});
        return false;
    }
    if (cater.io.feedsInput(&input, &output)) {
        cater.io.eprint("cat: input is output\n", .{});
        return false;
    }
    if (input.st_mode & abi.S_IFMT == abi.S_IFIFO or output.st_mode & abi.S_IFMT == abi.S_IFIFO) {
        while (true) {
            const n = api.splice(fd, null, 1, null, abi.PIPE_BUF, 0);
            if (n == abi.negErrno(.EINTR)) continue;
            if (n == abi.negErrno(.EINVAL)) break;
            if (n == 0) return true;
            if (n < 0) {
                cater.io.eprint("cat: transfer failed ({d})\n", .{n});
                return false;
            }
        }
    }
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = api.read(fd, &buf);
        if (n == abi.negErrno(.EINTR)) continue;
        if (n < 0) {
            cater.io.eprint("cat: read failed ({d})\n", .{n});
            return false;
        }
        if (n == 0) return true;
        cater.io.writeFully(1, buf[0..@intCast(n)]) catch {
            cater.io.eprint("cat: write failed\n", .{});
            return false;
        };
    }
}
