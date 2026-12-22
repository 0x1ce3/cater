//! Userspace descriptor inventory. Each row is advisory. A process can
//! exit, seek or reuse an fd between the directory, fdinfo and link reads.
//! Escape control bytes before writing any file name to a terminal.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const procfs = cater.procfs;
const io = cater.io;

const usage = "usage: pfiles [-v] [pid]\n" ++
    "List open files. Use 0 for this process and -v for offsets, octal flags, inodes and pipe occupancy.\n";

fn target(path: []const u8) !void {
    var start: usize = 0;
    for (path, 0..) |c, i| {
        if (c >= ' ' and c <= '~' and c != '\\') continue;
        try io.writeFully(1, path[start..i]);
        const hex = "0123456789abcdef";
        try io.writeFully(1, &.{ '\\', 'x', hex[c >> 4], hex[c & 15] });
        start = i + 1;
    }
    try io.writeFully(1, path[start..]);
    try io.writeFully(1, "\n");
}

fn printRow(dir: i32, fd: u32, verbose: bool) !void {
    var label: [16]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&label, "{d}", .{fd}, 0) catch unreachable;
    var storage: [4097]u8 = undefined;
    var prefix: [96]u8 = undefined;
    if (!verbose) {
        const path = try procfs.readLink(dir, name, &storage);
        try io.writeFully(1, try std.fmt.bufPrint(&prefix, "{d:>2} ", .{fd}));
        return target(path);
    }

    // Retry an observed replacement. There is no atomic cross-file
    // snapshot and a close followed by a reopen can reuse the same inode.
    for (0..3) |_| {
        const info = try procfs.descriptor(dir, fd);
        const path = try procfs.readLink(dir, name, &storage);
        var st: p.Stat = undefined;
        const n = api.fstatat(dir, name, &st, 0);
        if (n == p.negErrno(.ENOENT)) return error.Missing;
        if (n < 0) return error.StatFailed;
        if (st.st_ino != info.ino) continue;
        try io.writeFully(1, try std.fmt.bufPrint(&prefix, "{d:>2} {d:>10} {o:0>8} {d:>12} ", .{
            fd, info.pos, info.flags, info.ino,
        }));
        if (info.pipe_size) |capacity|
            try io.writeFully(1, try std.fmt.bufPrint(&prefix, "[{d}/{d} bytes] ", .{ info.pipe_bytes.?, capacity }));
        return target(path);
    }
    return error.Changed;
}

fn inventory(pid: u32, verbose: bool) !void {
    var path: [32]u8 = undefined;
    const directory: [*:0]const u8 = if (pid == 0) "/proc/self/fd" else try std.fmt.bufPrintSentinel(&path, "/proc/{d}/fd", .{pid}, 0);
    const dir = try cater.directory.open(p.AT_FDCWD, directory);
    defer _ = api.close(dir);
    try io.writeFully(1, if (verbose) "FD        POS    FLAGS        INODE TARGET\n" else "FD TARGET\n");
    var iter: cater.directory.Iterator = .{};
    while (try iter.next(dir)) |entry| {
        const fd = try std.fmt.parseInt(u32, entry.name, 10);
        printRow(dir, fd, verbose) catch |err| switch (err) {
            error.Missing, error.Changed => {
                var line: [32]u8 = undefined;
                try io.writeFully(1, try std.fmt.bufPrint(&line, "{d:>2} [unavailable]\n", .{fd}));
            },
            else => return err,
        };
    }
}

fn invalid() u8 {
    io.writeAll(2, usage);
    return 2;
}

/// Return one for an unreadable process or output failure and two for misuse.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const verbose = args.len > 1 and std.mem.eql(u8, args[1], "-v");
    const rest = args[if (verbose) @as(usize, 2) else 1..];
    if (rest.len > 1) return invalid();
    var pid: u32 = 0;
    if (rest.len != 0) {
        for (rest[0]) |c| if (!std.ascii.isDigit(c)) return invalid();
        pid = std.fmt.parseInt(u32, rest[0], 10) catch return invalid();
    }
    inventory(pid, verbose) catch |err| {
        io.eprint("pfiles: pid {d}: {s}\n", .{ pid, @errorName(err) });
        return 1;
    };
    return 0;
}
