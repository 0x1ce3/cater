//! Userspace log reader and console controls. Each invocation owns its
//! cursor. Only explicit clear operations advance the shared clear mark.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const logs = cater.logs;
const k = cater.abi.kmsg;
const p = cater.abi.posix;
const eq = std.mem.eql;

const usage =
    \\usage: dmesg [-w|-W] [-r] [-t] [-k|-u] [-l levels] [-f facilities]
    \\             [--count N] [--timeout idle] [--all]
    \\       dmesg -C|-c|-D|-E|-n level|--stats
    \\  -w  replay and follow    -W  follow new messages only
    \\  -k  kernel only          -u  userspace only
    \\  -r  raw priorities       -t  omit timestamps
    \\  -l  e.g. warn+,debug     -f  e.g. daemon,local0
    \\  -C  clear                -c  read and clear
    \\  -D  console off          -E  console on       -n  threshold 1..8
    \\
;

const Plan = struct {
    raw: bool = false,
    stamp: bool = true,
    all: bool = false,
    follow: bool = false,
    fresh: bool = false,
    source: enum { both, kernel, user } = .both,
    levels: u8 = 255,
    facilities: ?std.bit_set.Static(256) = null,
    count: u64 = std.math.maxInt(u64),
    idle: ?u64 = null,

    fn parse(args: []const [:0]const u8) !Plan {
        var plan = Plan{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const opt = args[i];
            if (eq(u8, opt, "-r")) {
                plan.raw = true;
            } else if (eq(u8, opt, "-t")) {
                plan.stamp = false;
            } else if (eq(u8, opt, "--all")) {
                plan.all = true;
            } else if (eq(u8, opt, "-w") or eq(u8, opt, "-W")) {
                if (plan.follow) return error.Conflict;
                plan.follow = true;
                plan.fresh = opt[1] == 'W';
            } else if (eq(u8, opt, "-k") or eq(u8, opt, "-u")) {
                if (plan.source != .both) return error.Conflict;
                plan.source = if (opt[1] == 'k') .kernel else .user;
            } else {
                i += 1;
                if (i == args.len) return error.MissingValue;
                const val = args[i];
                if (eq(u8, opt, "-l")) {
                    plan.levels = try logs.levelMask(val);
                } else if (eq(u8, opt, "-f")) {
                    var mask = std.bit_set.Static(256).empty;
                    var it = std.mem.splitScalar(u8, val, ',');
                    while (it.next()) |part| mask.set(try logs.facility(part));
                    plan.facilities = mask;
                } else if (eq(u8, opt, "--count")) {
                    plan.count = try std.fmt.parseInt(u64, val, 10);
                    if (plan.count == 0) return error.BadCount;
                } else if (eq(u8, opt, "--timeout")) {
                    plan.idle = try @import("timeout_args.zig").duration(val);
                } else return error.InvalidOption;
            }
        }
        if ((plan.all and plan.fresh) or (plan.idle != null and !plan.follow)) return error.Conflict;
        return plan;
    }

    fn match(self: *const Plan, m: k.Message) bool {
        if (self.source == .kernel and m.facility() != 0) return false;
        if (self.source == .user and m.facility() == 0) return false;
        if (self.facilities) |mask| if (!mask.isSet(m.facility())) return false;
        return self.levels & (@as(u8, 1) << m.level()) != 0;
    }
};

fn display(plan: *const Plan, m: k.Message) !void {
    var storage: [k.record_limit + 48]u8 = undefined;
    var out = std.Io.Writer.fixed(&storage);
    if (plan.raw) try out.print("<{d}>", .{m.priority});
    if (plan.stamp) try out.print("[{d}.{d:0>6}] ", .{ m.micros / 1000000, m.micros % 1000000 });
    if (!plan.raw) {
        try logs.writePriority(&out, m.priority);
        try out.writeByte(' ');
    }
    try out.print("{s}\n", .{m.text});
    try io.writeFully(1, out.buffered());
}

fn stream(plan: *const Plan) !u8 {
    var reader = try logs.Reader.init(if (plan.fresh) .end else if (plan.all) .oldest else .cleared);
    defer reader.deinit();
    var remaining = plan.count;
    var lost = false;
    while (remaining != 0) {
        const result = reader.next(if (plan.follow) plan.idle else 0) catch |err| {
            if (err != error.Overrun) return err;
            io.eprint("dmesg: records lost, resuming at oldest available\n", .{});
            lost = true;
            continue;
        };
        const msg = result orelse {
            if (plan.follow) return 124;
            break;
        };
        if (!plan.match(msg)) continue;
        try display(plan, msg);
        remaining -= 1;
    }
    return @intFromBool(lost);
}

fn control(action: k.Action, value: u32) !i64 {
    const result = api.klogctl(action, null, value);
    if (result < 0) return error.ControlFailed;
    return result;
}

fn readClear() !void {
    const size: u32 = @intCast(try control(.size_buffer, 0));
    const address = api.mmap(0, size, p.PROT_READ | p.PROT_WRITE, p.MAP_ANONYMOUS | p.MAP_PRIVATE, -1, 0);
    if (address < 0) return error.MapFailed;
    defer _ = api.munmap(@intCast(address), size);
    const buf: [*]u8 = @ptrFromInt(@as(usize, @intCast(address)));
    const bytes = api.klogctl(.read_clear, buf, size);
    if (bytes < 0) return error.ReadFailed;
    try io.writeFully(1, buf[0..@intCast(bytes)]);
}

fn run(args: []const [:0]const u8) !u8 {
    if (args.len == 2) {
        const arg = args[1];
        if (eq(u8, arg, "--help")) {
            try io.writeFully(1, usage);
            return 0;
        }
        if (eq(u8, arg, "--stats")) {
            io.print("capacity={d} unread={d}\n", .{ try control(.size_buffer, 0), try control(.size_unread, 0) });
            return 0;
        }
        if (eq(u8, arg, "-c")) {
            try readClear();
            return 0;
        }
        for ([_]struct { []const u8, k.Action }{ .{ "-C", .clear }, .{ "-D", .console_off }, .{ "-E", .console_on } }) |entry| {
            if (!eq(u8, arg, entry[0])) continue;
            _ = try control(entry[1], 0);
            return 0;
        }
    }
    if (args.len == 3 and eq(u8, args[1], "-n")) {
        const value = std.fmt.parseInt(u8, args[2], 10) catch return error.Usage;
        if (value < 1 or value > 8) return error.Usage;
        _ = try control(.console_level, value);
        return 0;
    }
    const plan = Plan.parse(args) catch return error.Usage;
    return stream(&plan);
}

/// Run the requested control or process a private log stream.
pub fn main(args: []const [:0]const u8, _: cater.command.Environment) u8 {
    return run(args) catch |err| {
        if (err == error.Usage) {
            io.writeAll(2, usage);
            return 2;
        }
        io.eprint("dmesg: {s}\n", .{@errorName(err)});
        return 1;
    };
}
