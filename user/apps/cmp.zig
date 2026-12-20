//! Userspace binary comparison. Two private descriptors and bounded buffers
//! allow independent short reads without mistaking a block boundary for EOF.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;

fn regular(name: [:0]const u8) !i32 {
    const raw = api.open(name.ptr, abi.O_RDONLY, 0);
    if (raw < 0) return error.OpenFailed;
    const fd: i32 = @intCast(raw);
    errdefer _ = api.close(fd);
    var st: abi.Stat = undefined;
    if (api.fstat(fd, &st) < 0 or st.st_mode & abi.S_IFMT != abi.S_IFREG) return error.NotRegular;
    return fd;
}

fn fill(fd: i32, buf: []u8) ![]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = api.read(fd, buf[n..]);
        if (rc < 0) return error.ReadFailed;
        if (rc == 0) break;
        n += @intCast(rc);
    }
    return buf[0..n];
}

fn compare(first: [:0]const u8, second: [:0]const u8) !u8 {
    const left = try regular(first);
    defer _ = api.close(left);
    const right = try regular(second);
    defer _ = api.close(right);
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const x = try fill(left, &a);
        const y = try fill(right, &b);
        const n = @min(x.len, y.len);
        if (!std.mem.eql(u8, x[0..n], y[0..n])) {
            var i: usize = 0;
            while (x[i] == y[i]) i += 1;
            cater.io.print("{s} {s} differ: byte {d}\n", .{ first, second, offset + i + 1 });
            return 1;
        }
        offset += n;
        if (x.len != y.len) {
            cater.io.print("cmp: EOF on {s} after byte {d}\n", .{ if (x.len < y.len) first else second, offset });
            return 1;
        }
        if (n < a.len) return 0;
    }
}

/// Exit with 0 for equality, 1 for a difference and 2 for an error.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 3) {
        cater.io.eprint("usage: cmp file1 file2\n", .{});
        return 2;
    }
    return compare(args[1], args[2]) catch |err| {
        cater.io.eprint("cmp: {s} {s}: {s}\n", .{ args[1], args[2], @errorName(err) });
        return 2;
    };
}
