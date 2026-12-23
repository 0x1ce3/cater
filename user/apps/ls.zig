//! Userspace directory listing. Resolve long-format metadata relative to
//! the retained directory. No child must be opened to display its fields.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;

const usage = "usage: ls [-ld] [-u|-c] [path]\n";
const Field = enum { modify, access, change };
const Options = struct {
    long: bool = false,
    directory: bool = false,
    field: Field = .modify,
};

fn kindChar(kind: u8) u8 {
    return switch (kind) {
        p.DT_DIR => 'd',
        p.DT_CHR => 'c',
        p.DT_FIFO => 'p',
        p.DT_SOCK => 's',
        p.DT_LNK => 'l',
        p.DT_REG => '-',
        else => '?',
    };
}

fn show(opts: Options, parent: i32, name: [:0]const u8) !void {
    var st: p.Stat = undefined;
    const rc = api.fstatat(parent, name.ptr, &st, p.AT_SYMLINK_NOFOLLOW);
    if (rc < 0) return error.StatFailed;
    const kind: u8 = @intCast((st.st_mode & p.S_IFMT) >> 12);
    if (!opts.long) {
        cater.io.print("{c} {s}\n", .{ kindChar(kind), name });
        return;
    }
    const ts: p.Timespec = switch (opts.field) {
        .modify => cater.datetime.fileTimes(st)[1],
        .access => cater.datetime.fileTimes(st)[0],
        .change => .{ .tv_sec = st.st_ctime, .tv_nsec = st.st_ctime_nsec },
    };
    var buf: [48]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    cater.datetime.render(&w, ts, "%F %T") catch try w.writeByte('?');
    cater.io.print("{c} {o:0>4} {d:>10} {s} {s}", .{ kindChar(kind), st.st_mode & 0o7777, @abs(st.st_size), w.buffered(), name });
    if (kind == p.DT_LNK) {
        var text: [4096]u8 = undefined;
        const n = api.readlinkat(parent, name.ptr, &text);
        if (n >= 0) {
            try cater.io.writeFully(1, " -> ");
            try cater.io.writeFully(1, text[0..@intCast(n)]);
        }
    }
    try cater.io.writeFully(1, "\n");
}

fn list(opts: Options, path: [:0]const u8) !void {
    var info: p.Stat = undefined;
    if (opts.directory or (api.fstatat(p.AT_FDCWD, path.ptr, &info, p.AT_SYMLINK_NOFOLLOW) == 0 and
        info.st_mode & p.S_IFMT == p.S_IFLNK)) return show(opts, p.AT_FDCWD, path);
    const raw = api.open(path.ptr, p.O_RDONLY | p.O_DIRECTORY, 0);
    if (raw == p.negErrno(.ENOTDIR)) return show(opts, p.AT_FDCWD, path);
    if (raw < 0) return error.OpenFailed;
    const fd: i32 = @intCast(raw);
    defer _ = api.close(fd);
    var iter = cater.directory.Iterator{};
    while (try iter.next(fd)) |entry| {
        if (opts.long) {
            try show(opts, fd, entry.name);
        } else {
            cater.io.print("{c} {s}\n", .{ kindChar(entry.kind), entry.name });
        }
    }
}

fn help(status: u8) u8 {
    cater.io.writeAll(if (status == 0) 1 else 2, usage);
    return status;
}

/// List one file or directory. Long rows use UTC access, change or write time.
pub fn main(args: []const [:0]const u8) u8 {
    var opts = Options{};
    var rest = args[1..];
    while (rest.len > 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const flag = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        if (std.mem.eql(u8, flag, "--help")) return help(0);
        if (flag.len == 1) return help(2);
        for (flag[1..]) |c| switch (c) {
            'l' => opts.long = true,
            'd' => opts.directory = true,
            'u' => opts.field = .access,
            'c' => opts.field = .change,
            else => return help(2),
        };
    }
    if (rest.len > 1 or (!opts.long and opts.field != .modify)) return help(2);
    const path: [:0]const u8 = if (rest.len == 0) "." else rest[0];
    list(opts, path) catch |err| {
        cater.io.eprint("ls: {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };
    return 0;
}
