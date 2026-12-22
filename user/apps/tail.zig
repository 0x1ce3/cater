//! Userspace file suffixes and live log following. Register the open
//! inode before reading, drain the old file before switching names, and
//! keep the output cursor independent of the description's seek offset.

const std = @import("std");
const cater = @import("cater");
const syntax = @import("tail_args.zig");
const api = cater.posix;
const p = cater.abi.posix;
const n = cater.abi.inotify;
const io = cater.io;
const Reader = cater.notify.Reader;
const eq = std.mem.eql;

const usage =
    \\usage: tail [-n lines | -c bytes] [-q|-v] [--] [file ...]
    \\       tail [-n lines | -c bytes] [-f|-F] file
    \\  Default: last 10 lines. Use +N to start at line or byte N.
    \\  -f  follow the descriptor      -F  follow the name and retry
    \\  -q  omit headers               -v  always print headers
    \\
;

const File = struct {
    fd: i32,
    st: p.Stat,
    offset: u64 = 0,
    skip: u64 = 0,

    fn init(fd: i32) !File {
        var st: p.Stat = undefined;
        var output: p.Stat = undefined;
        if (api.fstat(fd, &st) != 0 or api.fstat(1, &output) != 0) return error.StatFailed;
        if (io.feedsInput(&st, &output)) return error.InputIsOutput;
        if (st.st_mode & p.S_IFMT == p.S_IFDIR) return error.IsDirectory;
        return .{ .fd = fd, .st = st };
    }

    fn open(path: [:0]const u8) !File {
        const fd = api.open(path.ptr, p.O_RDONLY | p.O_CLOEXEC, 0);
        if (fd == p.negErrno(.ENOENT)) return error.Missing;
        if (fd < 0) return error.OpenFailed;
        errdefer _ = api.close(@intCast(fd));
        return init(@intCast(fd));
    }

    fn close(self: File) void {
        _ = api.close(self.fd);
    }

    fn read(self: *const File, offset: u64, buf: []u8) !usize {
        while (true) {
            const count = api.pread(self.fd, buf, offset);
            if (count == p.negErrno(.EINTR)) continue;
            if (count < 0) return error.ReadFailed;
            return @intCast(count);
        }
    }

    fn suffix(self: *const File, end: u64, count: u64) !u64 {
        if (count == 0) return end;
        var scan = syntax.Reverse{ .remaining = count };
        var top = end;
        var buf: [4096]u8 = undefined;
        while (top != 0) {
            const at = top -| buf.len;
            var have: usize = 0;
            while (have < top - at) {
                const got = try self.read(at + have, buf[have .. top - at]);
                if (got == 0) return error.FileChanged;
                have += got;
            }
            if (scan.start(buf[0..have])) |index| return at + index;
            top = at;
        }
        return 0;
    }

    fn select(self: *File, plan: syntax.Plan) !void {
        const end: u64 = @intCast(self.st.st_size);
        if (plan.from_start) {
            self.skip = plan.count -| 1;
        } else if (plan.unit == .bytes) {
            self.offset = end -| plan.count;
        } else {
            self.offset = try self.suffix(end, plan.count);
        }
    }

    // Bound each pass by one size sample even when a writer keeps growing
    // the inode. A later notification covers data beyond that sample.
    fn drain(self: *File, unit: syntax.Unit, refresh: bool) !void {
        if (refresh and api.fstat(self.fd, &self.st) != 0) return error.StatFailed;
        const end: u64 = @intCast(self.st.st_size);
        if (end < self.offset) {
            self.offset = 0;
            self.skip = 0;
            io.eprint("tail: file truncated\n", .{});
        }
        if (unit == .bytes) {
            const skipped = @min(self.skip, end - self.offset);
            self.offset += skipped;
            self.skip -= skipped;
        }
        var buf: [4096]u8 = undefined;
        while (self.offset < end) {
            const count = try self.read(self.offset, buf[0..@min(end - self.offset, buf.len)]);
            if (count == 0) break;
            self.offset += count;
            try io.writeFully(1, syntax.skip(unit, &self.skip, buf[0..count]));
        }
    }

    fn regular(self: File) bool {
        return self.st.st_mode & p.S_IFMT == p.S_IFREG;
    }
};

fn heading(path: []const u8, separator: bool) !void {
    if (separator) try io.writeFully(1, "\n");
    try io.writeFully(1, "==> ");
    try io.writeEscaped(1, path);
    try io.writeFully(1, " <==\n");
}

fn display(path: [:0]const u8, plan: syntax.Plan, separator: bool) !void {
    const stdin = eq(u8, path, "-");
    var file = if (stdin) try File.init(0) else try File.open(path);
    defer if (!stdin) file.close();
    if (plan.headers orelse (plan.paths.len > 1)) try heading(if (stdin) "standard input" else path, separator);
    if (stdin or !file.regular()) return @import("tail_stream.zig").show(file.fd, plan);
    try file.select(plan);
    try file.drain(plan.unit, false);
}

const Tracker = struct {
    reader: Reader,
    file: ?File = null,
    inode: ?i32 = null,
    parent: ?i32 = null,

    fn deinit(self: *Tracker) void {
        if (self.file) |file| file.close();
        self.reader.deinit();
    }

    fn directory(self: *Tracker, path: [:0]const u8) !void {
        var buf: [256]u8 = undefined;
        const dir: [:0]const u8 = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i|
            try std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..@max(1, i)]}, 0)
        else
            ".";
        const mask = n.IN_ONLYDIR | n.IN_CREATE | n.IN_DELETE | n.IN_MOVE | n.IN_MOVE_SELF | n.IN_DELETE_SELF;
        const wd = self.reader.add(dir.ptr, mask) catch |err| switch (err) {
            error.Missing => null,
            else => return err,
        };
        if (self.parent) |old| {
            if (old != wd) self.reader.remove(old) catch {};
        }
        self.parent = wd;
    }

    fn attach(self: *Tracker, plan: syntax.Plan, initial: bool) !void {
        const path = plan.paths[0];
        var next = File.open(path) catch |err| {
            if (err == error.Missing and plan.follow == .name) return;
            return err;
        };
        errdefer next.close();
        if (!next.regular()) return error.NotRegular;
        if (self.file) |old| {
            if (old.st.st_ino == next.st.st_ino and old.st.st_dev == next.st.st_dev) {
                next.close();
                return;
            }
        }
        // Watch the descriptor link so rotation between open and add_watch
        // cannot accidentally subscribe to the replacement inode.
        var link: [48]u8 = undefined;
        const target = try std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{next.fd}, 0);
        const wd = self.reader.add(target.ptr, n.IN_MODIFY | n.IN_ATTRIB | n.IN_MOVE_SELF | n.IN_DELETE_SELF) catch |err| {
            if (err == error.Missing and plan.follow == .name) {
                next.close();
                return;
            }
            return err;
        };
        if (initial) next.select(plan) catch |err| {
            if (err != error.FileChanged) return err;
        };
        if (self.inode) |old| self.reader.remove(old) catch {};
        if (self.file) |old| old.close();
        self.file = next;
        self.inode = wd;
    }

    fn update(self: *Tracker, plan: syntax.Plan) !void {
        if (self.file) |*old| try old.drain(plan.unit, true);
        if (plan.follow == .descriptor) return;
        const path = plan.paths[0];
        if (self.parent == null) try self.directory(path);
        if (self.file) |file| {
            var st: p.Stat = undefined;
            const rc = api.stat(path.ptr, &st);
            if (rc == p.negErrno(.ENOENT)) return;
            if (rc != 0) return error.StatFailed;
            if (file.st.st_ino == st.st_ino and file.st.st_dev == st.st_dev) return;
        }
        try self.attach(plan, false);
        if (self.file) |*file| try file.drain(plan.unit, true);
    }
};

fn follow(plan: syntax.Plan) !void {
    var tracker = Tracker{ .reader = try Reader.init() };
    defer tracker.deinit();
    const path = plan.paths[0];
    if (plan.follow == .name) try tracker.directory(path);
    try tracker.attach(plan, true);
    if (plan.headers orelse false) try heading(path, false);
    while (true) {
        try tracker.update(plan);
        // Parent watches cover rotation. A periodic name check also handles
        // an absent parent, moved ancestor or a changed symbolic link.
        const timeout: ?u64 = if (plan.follow == .name) std.time.ns_per_s else null;
        const event = try tracker.reader.next(timeout) orelse continue;
        const mask = event.header.mask;
        if (mask & n.IN_Q_OVERFLOW != 0) {
            io.eprint("tail: notification overflow, checking file state\n", .{});
            if (plan.follow == .name) try tracker.directory(path);
        }
        if (event.header.wd == tracker.parent and mask & (n.IN_MOVE_SELF | n.IN_DELETE_SELF | n.IN_IGNORED) != 0)
            try tracker.directory(path);
    }
}

fn report(path: []const u8, err: anyerror) void {
    io.writeAll(2, "tail: ");
    io.writeEscaped(2, path) catch return;
    io.eprint(" ({s})\n", .{@errorName(err)});
}

/// Print one or more suffixes, or keep a single named log open.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and eq(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = syntax.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    if (plan.follow != .none) {
        follow(plan) catch |err| report(plan.paths[0], err);
        return 1;
    }
    const stdin = [_][:0]const u8{"-"};
    const paths = if (plan.paths.len == 0) &stdin else plan.paths;
    var status: u8 = 0;
    var printed = false;
    for (paths) |path| {
        display(path, plan, printed) catch |err| {
            report(path, err);
            status = 1;
            continue;
        };
        printed = true;
    }
    return status;
}
