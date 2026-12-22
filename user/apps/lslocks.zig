//! Userspace advisory lock diagnostics. Read one retained /proc/locks
//! snapshot in order and keep at most one partial line across reads.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const locks = cater.locks;
const io = cater.io;
const eq = std.mem.eql;
const usage = "usage: lslocks [-n] [-b] [-p pid] [-i inode]\n";

const Filter = struct {
    header: bool = true,
    blocked: bool = false,
    pid: ?i32 = null,
    ino: ?u64 = null,

    fn parse(args: []const [:0]const u8) !Filter {
        var filter: Filter = .{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(u8, arg, "-n") or eq(u8, arg, "--noheadings")) {
                filter.header = false;
            } else if (eq(u8, arg, "-b") or eq(u8, arg, "--blocked")) {
                filter.blocked = true;
            } else {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                if (eq(u8, arg, "-p") or eq(u8, arg, "--pid")) {
                    filter.pid = try std.fmt.parseInt(i32, args[i], 10);
                    if (filter.pid.? < -1) return error.InvalidPid;
                } else if (eq(u8, arg, "-i") or eq(u8, arg, "--inode")) {
                    filter.ino = try std.fmt.parseInt(u64, args[i], 10);
                } else return error.InvalidOption;
            }
        }
        return filter;
    }

    fn display(self: Filter, row: locks.Row) !void {
        if (self.blocked and !row.waiting) return;
        if (self.pid) |pid| if (row.pid != pid) return;
        if (self.ino) |ino| if (row.ino != ino) return;
        var buf: [160]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try w.print("{d} {s} {s} {s} {d} {d} {d} ", .{
            row.id,             if (row.waiting) "WAIT" else "HELD", @tagName(row.kind),
            @tagName(row.mode), row.pid,                             row.ino,
            row.first,
        });
        if (row.last) |last| try w.print("{d}\n", .{last}) else try w.writeAll("EOF\n");
        try io.writeFully(1, w.buffered());
    }
};

fn list(filter: Filter) !void {
    const result = api.open("/proc/locks", p.O_RDONLY | p.O_CLOEXEC, 0);
    if (result < 0) return error.OpenFailed;
    const fd: i32 = @intCast(result);
    defer _ = api.close(fd);
    if (filter.header) try io.writeFully(1, "ID STATE TYPE MODE PID INODE START END\n");
    var buf: [4096]u8 = undefined;
    var stream: locks.Stream = .{};
    while (true) {
        const n = api.read(fd, &buf);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        for (buf[0..@intCast(n)]) |c| {
            if (try stream.feed(c)) |row| try filter.display(row);
        }
    }
    try stream.finish();
}

/// Print one row per grant and waiter, using a common id for conflicts.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and eq(u8, args[1], "--help")) {
        io.writeAll(1, usage ++ "Use -b for blocked requests or -p -1 for OFD locks.\n");
        return 0;
    }
    const filter = Filter.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    list(filter) catch |err| {
        io.eprint("lslocks: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}
