//! Userspace UTC date command. Parse and format in private buffers before
//! writing one complete line. No clock or device is ever modified.

const std = @import("std");
const cater = @import("cater");
const abi = cater.abi.posix;
const api = cater.posix;
const utc = cater.datetime;
const eql = std.mem.eql;

const usage =
    "usage: date [-u] [-I] [--rtc | -d TIME | -r FILE] [+FORMAT]\n" ++
    "  TIME    @seconds[.fraction] or YYYY-MM-DD[Thh:mm:ss[.fraction][Z]]\n" ++
    "  FORMAT  %F %T %R %Y %m %d %H %M %S %s %N %Z %z %a %A %b %B %j %w %u %%\n";

fn hardware() !abi.Timespec {
    const raw = api.open("/dev/rtc0", abi.O_RDONLY | abi.O_CLOEXEC, 0);
    if (raw < 0) return error.NoHardwareClock;
    const fd: i32 = @intCast(raw);
    defer _ = api.close(fd);
    var record: abi.RtcTime = undefined;
    if (api.rtcReadTime(fd, &record) < 0) return error.ClockReadFailed;
    return utc.fromRtc(record);
}

fn run(argv: []const [:0]const u8) !void {
    var format: ?[]const u8 = null;
    var input: ?abi.Timespec = null;
    var rtc = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(u8, arg, "-u") or eql(u8, arg, "--utc")) continue;
        if (eql(u8, arg, "--rtc")) {
            if (rtc or input != null) return error.Usage;
            rtc = true;
        } else if (eql(u8, arg, "-r")) {
            i += 1;
            if (i >= argv.len or input != null or rtc) return error.Usage;
            var st: abi.Stat = undefined;
            if (api.stat(argv[i].ptr, &st) < 0) return error.StatFailed;
            input = utc.fileTimes(st)[1];
        } else if (eql(u8, arg, "-d")) {
            i += 1;
            if (i >= argv.len or input != null or rtc) return error.Usage;
            input = try utc.parse(argv[i]);
        } else if (eql(u8, arg, "-I") and format == null) {
            format = "%F";
        } else if (arg.len != 0 and arg[0] == '+' and format == null) {
            format = arg[1..];
        } else return error.Usage;
    }
    const ts = input orelse if (rtc) try hardware() else blk: {
        var now: abi.Timespec = undefined;
        if (api.clockGettime(abi.CLOCK_REALTIME, &now) < 0) return error.ClockReadFailed;
        break :blk now;
    };
    var storage: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&storage);
    try utc.render(&w, ts, format orelse "%F %T %Z");
    try w.writeByte('\n');
    try cater.io.writeFully(1, w.buffered());
}

/// Return 2 for invalid input and 1 for clock or output errors.
pub fn main(argv: []const [:0]const u8) u8 {
    if (argv.len == 2 and eql(u8, argv[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    run(argv) catch |err| {
        if (err == error.Usage) cater.io.writeAll(2, usage) else cater.io.eprint("date: {s}\n", .{@errorName(err)});
        return switch (err) {
            error.InvalidTime, error.InvalidFormat, error.Usage => 2,
            else => 1,
        };
    };
    return 0;
}
