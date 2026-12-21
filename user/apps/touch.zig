//! Userspace timestamp updates. One atomic request per target, retaining the
//! newly created file descriptor across the update to avoid another lookup.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const eql = std.mem.eql;
const usage = "usage: touch [-acmh] [-d TIME | -r REFERENCE] [--] FILE...\n";
const Pair = [2]p.Timespec;

const Options = struct {
    access: bool = false,
    modify: bool = false,
    create: bool = true,
    follow: bool = true,
    source: ?Pair = null,

    fn stamps(self: Options) Pair {
        var values = self.source orelse Pair{ .{ .tv_nsec = p.UTIME_NOW }, .{ .tv_nsec = p.UTIME_NOW } };
        if (self.access and !self.modify) values[1] = .{ .tv_nsec = p.UTIME_OMIT };
        if (self.modify and !self.access) values[0] = .{ .tv_nsec = p.UTIME_OMIT };
        return values;
    }

    fn touch(self: Options, path: [*:0]const u8) i64 {
        const times = self.stamps();
        const flags: u32 = if (self.follow) 0 else p.AT_SYMLINK_NOFOLLOW;
        const rc = api.utimensat(p.AT_FDCWD, path, &times, flags);
        if (rc != p.negErrno(.ENOENT)) return rc;
        if (!self.create) return 0;
        const fd = api.open(path, p.O_WRONLY | p.O_CREAT | p.O_EXCL | p.O_CLOEXEC, 0o666);
        if (fd == p.negErrno(.EEXIST)) return api.utimensat(p.AT_FDCWD, path, &times, flags);
        if (fd < 0) return fd;
        const updated = api.futimens(@intCast(fd), &times);
        const closed = api.close(@intCast(fd));
        return if (updated < 0) updated else closed;
    }
};

fn run(args: []const [:0]const u8) !u8 {
    var opts = Options{};
    var rest = args[1..];
    while (rest.len > 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const arg = rest[0];
        rest = rest[1..];
        if (eql(u8, arg, "--")) break;
        if (eql(u8, arg, "-d") or eql(u8, arg, "-r")) {
            if (opts.source != null or rest.len == 0) return error.Usage;
            if (arg[1] == 'd') {
                const ts = try cater.datetime.parse(rest[0]);
                opts.source = .{ ts, ts };
            } else {
                var st: p.Stat = undefined;
                if (api.stat(rest[0].ptr, &st) < 0) {
                    cater.io.eprint("touch: cannot stat '{s}'\n", .{rest[0]});
                    return 1;
                }
                opts.source = cater.datetime.fileTimes(st);
            }
            rest = rest[1..];
            continue;
        }
        if (arg.len < 2) return error.Usage;
        for (arg[1..]) |c| switch (c) {
            'a' => opts.access = true,
            'm' => opts.modify = true,
            'c' => opts.create = false,
            'h' => opts.follow = false,
            else => return error.Usage,
        };
    }
    if (rest.len == 0) return error.Usage;
    var status: u8 = 0;
    for (rest) |target| {
        const rc = opts.touch(target.ptr);
        if (rc < 0) {
            cater.io.eprint("touch: {s} ({d})\n", .{ target, rc });
            status = 1;
        }
    }
    return status;
}

/// Continue after target errors. Reject invalid options before modifying files.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and eql(u8, args[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    return run(args) catch |err| {
        if (err == error.Usage) cater.io.writeAll(2, usage) else cater.io.eprint("touch: {s}\n", .{@errorName(err)});
        return 2;
    };
}
