//! Userspace file event monitor. Paths borrow argv. The owner drains a
//! bounded inotify queue and treats overflow as a failed observation.

const std = @import("std");
const cater = @import("cater");
const n = cater.abi.inotify;
const io = cater.io;
const eq = std.mem.eql;

const usage =
    \\usage: inotify [-v] [-P] [-x] [-e events] [-n count] [-t idle] [--] path ...
    \\  -v  print each watch before waiting     -P  watch a final symlink
    \\  -x  exclude activity after unlink       -t  return 124 on timeout
    \\  events: all,access,modify,attrib,close,open,move,create,delete,
    \\          close_write,close_nowrite,moved_from,moved_to,delete_self,move_self
    \\  output: watch events cookie path
    \\
;

const Plan = struct {
    mask: u32,
    count: ?u64 = null,
    idle: ?u64 = null,
    verbose: bool = false,
    paths: []const [:0]const u8,

    fn parse(args: []const [:0]const u8) !Plan {
        var plan = Plan{ .mask = 0, .paths = &.{} };
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (eq(u8, opt, "--")) {
                i += 1;
                break;
            }
            if (opt.len == 0 or opt[0] != '-') break;
            if (eq(u8, opt, "-v")) {
                plan.verbose = true;
            } else if (eq(u8, opt, "-P")) {
                plan.mask |= n.IN_DONT_FOLLOW;
            } else if (eq(u8, opt, "-x")) {
                plan.mask |= n.IN_EXCL_UNLINK;
            } else {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                if (eq(u8, opt, "-e")) {
                    plan.mask |= try cater.notify.parseMask(args[i]);
                } else if (eq(u8, opt, "-n")) {
                    plan.count = try std.fmt.parseInt(u64, args[i], 10);
                    if (plan.count.? == 0) return error.InvalidCount;
                } else if (eq(u8, opt, "-t")) {
                    plan.idle = try @import("timeout_args.zig").duration(args[i]);
                } else return error.InvalidOption;
            }
        }
        plan.paths = args[i..];
        if (plan.paths.len == 0 or plan.paths.len > 64) return error.InvalidPaths;
        if (plan.mask & n.IN_ALL_EVENTS == 0) plan.mask |= n.IN_ALL_EVENTS;
        return plan;
    }
};

const Watch = struct { wd: i32, path: []const u8 };

fn show(wd: i32, path: []const u8, event: ?n.Event) !void {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    if (event) |e| {
        try out.print("{d} ", .{wd});
        try cater.notify.writeMask(&out, e.header.mask);
        try out.print(" {d} ", .{e.header.cookie});
    } else {
        try out.print("watch {d} ", .{wd});
    }
    try io.writeFully(1, out.buffered());
    try io.writeEscaped(1, path);
    if (event) |e| {
        if (e.name.len != 0) {
            if (!std.mem.endsWith(u8, path, "/")) try io.writeFully(1, "/");
            try io.writeEscaped(1, e.name);
        }
    }
    try io.writeFully(1, "\n");
}

fn monitor(plan: Plan) !u8 {
    var queue = try cater.notify.Reader.init();
    defer queue.deinit();
    var watches: [64]Watch = undefined;
    var active: usize = 0;
    for (plan.paths) |path| {
        const wd = queue.add(path.ptr, plan.mask) catch |err| {
            try io.writeFully(2, "inotify: ");
            try io.writeEscaped(2, path);
            io.eprint(" ({s})\n", .{@errorName(err)});
            return 1;
        };
        for (watches[0..active]) |w| {
            if (w.wd == wd) break;
        } else {
            watches[active] = .{ .wd = wd, .path = path };
            active += 1;
            if (plan.verbose) try show(wd, path, null);
        }
    }

    var remaining = plan.count orelse std.math.maxInt(u64);
    while (active != 0 and remaining != 0) {
        const event = try queue.next(plan.idle) orelse return 124;
        if (event.header.mask & n.IN_Q_OVERFLOW != 0) {
            io.eprint("inotify: queue overflow, rescan watched paths\n", .{});
            return 1;
        }
        for (watches[0..active], 0..) |w, i| {
            if (w.wd != event.header.wd) continue;
            try show(w.wd, w.path, event);
            remaining -= 1;
            if (event.header.mask & n.IN_IGNORED != 0) {
                active -= 1;
                watches[i] = watches[active];
            }
            break;
        }
    }
    return 0;
}

/// Report one escaped path per event until a limit or the last removal.
pub fn main(args: []const [:0]const u8, _: cater.command.Environment) u8 {
    if (args.len == 2 and eq(u8, args[1], "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    const plan = Plan.parse(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
    return monitor(plan) catch |err| {
        io.eprint("inotify: {s}\n", .{@errorName(err)});
        return 1;
    };
}
