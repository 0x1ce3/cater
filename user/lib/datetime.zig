//! Userspace UTC calendar parsing and formatting. No process-wide timezone,
//! heap or mutable buffers. Callers own all inputs and formatted output.

const std = @import("std");
const abi = @import("cater_abi");
const Timespec = abi.posix.Timespec;
const Date = abi.calendar.Date;
const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

fn decimal(comptime T: type, s: []const u8) !T {
    if (s.len == 0) return error.InvalidTime;
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidTime;
    return std.fmt.parseInt(T, s, 10) catch return error.InvalidTime;
}

fn fraction(s: []const u8) !i64 {
    if (s.len == 0) return 0;
    if (s[0] != '.' or s.len > 10) return error.InvalidTime;
    var value = try decimal(i64, s[1..]);
    for (s.len..10) |_| value *= 10;
    return value;
}

fn epoch(s: []const u8) !Timespec {
    const neg = s.len > 0 and s[0] == '-';
    const body = if (neg or (s.len > 0 and s[0] == '+')) s[1..] else s;
    const end = std.mem.indexOfScalar(u8, body, '.') orelse body.len;
    const seconds = try decimal(i64, body[0..end]);
    const ns = try fraction(body[end..]);
    const whole = if (!neg) seconds else if (ns == 0) -seconds else -seconds - 1;
    _ = Date.fromUnix(whole) orelse return error.InvalidTime;
    return .{ .tv_sec = whole, .tv_nsec = if (neg and ns != 0) 1_000_000_000 - ns else ns };
}

/// Parse @seconds[.fraction], YYYY-MM-DD or YYYY-MM-DDThh:mm:ss[.fraction][Z].
pub fn parse(s: []const u8) !Timespec {
    if (s.len > 0 and s[0] == '@') return epoch(s[1..]);
    if (s.len < 10 or s[4] != '-' or s[7] != '-') return error.InvalidTime;
    var d = Date{
        .year = try decimal(u16, s[0..4]),
        .month = try decimal(u8, s[5..7]),
        .day = try decimal(u8, s[8..10]),
    };
    var ns: i64 = 0;
    if (s.len > 10) {
        if (s.len < 19 or (s[10] != 'T' and s[10] != ' ') or s[13] != ':' or s[16] != ':') return error.InvalidTime;
        d.hour = try decimal(u8, s[11..13]);
        d.minute = try decimal(u8, s[14..16]);
        d.second = try decimal(u8, s[17..19]);
        ns = try fraction(s[19 .. s.len - @as(usize, @intFromBool(s[s.len - 1] == 'Z'))]);
    }
    return .{ .tv_sec = d.toUnix() orelse return error.InvalidTime, .tv_nsec = ns };
}

/// Convert a validated Linux hardware clock record to Unix time.
pub fn fromRtc(record: abi.posix.RtcTime) !Timespec {
    const d = Date{
        .year = std.math.cast(u16, record.tm_year +| 1900) orelse return error.InvalidTime,
        .month = std.math.cast(u8, record.tm_mon +| 1) orelse return error.InvalidTime,
        .day = std.math.cast(u8, record.tm_mday) orelse return error.InvalidTime,
        .hour = std.math.cast(u8, record.tm_hour) orelse return error.InvalidTime,
        .minute = std.math.cast(u8, record.tm_min) orelse return error.InvalidTime,
        .second = std.math.cast(u8, record.tm_sec) orelse return error.InvalidTime,
    };
    return .{ .tv_sec = d.toUnix() orelse return error.InvalidTime };
}

/// Convert an extended metadata field for UTC display.
pub fn fromStatx(stamp: abi.posix.StatxTimestamp) Timespec {
    return .{ .tv_sec = stamp.tv_sec, .tv_nsec = stamp.tv_nsec };
}

/// Preserve access and modification as one pair, including subsecond fields.
pub fn fileTimes(st: abi.posix.Stat) [2]Timespec {
    return .{
        .{ .tv_sec = st.st_atime, .tv_nsec = st.st_atime_nsec },
        .{ .tv_sec = st.st_mtime, .tv_nsec = st.st_mtime_nsec },
    };
}

/// Write UTC date fields to a caller-owned stream. Unsupported directives fail.
pub fn render(w: *std.Io.Writer, ts: Timespec, format: []const u8) !void {
    const d = Date.fromUnix(ts.tv_sec) orelse return error.InvalidTime;
    if (ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) return error.InvalidTime;
    const day = d.weekday().?;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] != '%') {
            try w.writeByte(format[i]);
            continue;
        }
        i += 1;
        if (i >= format.len) return error.InvalidFormat;
        switch (format[i]) {
            'Y' => try w.print("{d:0>4}", .{d.year}),
            'm' => try w.print("{d:0>2}", .{d.month}),
            'd' => try w.print("{d:0>2}", .{d.day}),
            'H' => try w.print("{d:0>2}", .{d.hour}),
            'M' => try w.print("{d:0>2}", .{d.minute}),
            'S' => try w.print("{d:0>2}", .{d.second}),
            'F' => try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ d.year, d.month, d.day }),
            'T' => try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ d.hour, d.minute, d.second }),
            'R' => try w.print("{d:0>2}:{d:0>2}", .{ d.hour, d.minute }),
            'a' => try w.writeAll(weekdays[day][0..3]),
            'A' => try w.writeAll(weekdays[day]),
            'b' => try w.writeAll(months[d.month - 1][0..3]),
            'B' => try w.writeAll(months[d.month - 1]),
            'w' => try w.print("{d}", .{day}),
            'u' => try w.print("{d}", .{if (day == 0) @as(u8, 7) else day}),
            'j' => try w.print("{d:0>3}", .{d.ordinal().?}),
            's' => {
                if (ts.tv_sec < 0) try w.writeByte('-');
                try w.print("{d}", .{@abs(ts.tv_sec)});
            },
            'N' => try w.print("{d:0>9}", .{@abs(ts.tv_nsec)}),
            'Z' => try w.writeAll("UTC"),
            'z' => try w.writeAll("+0000"),
            '%' => try w.writeByte('%'),
            'n' => try w.writeByte('\n'),
            't' => try w.writeByte('\t'),
            else => return error.InvalidFormat,
        }
    }
}

test "UTC input normalizes negative fractions and rejects unrepresentable dates" {
    const t = std.testing;
    try t.expectEqual(Timespec{ .tv_sec = -1, .tv_nsec = 750_000_000 }, try parse("@-0.25"));
    try t.expectEqual(try parse("@-0.25"), try parse("1969-12-31T23:59:59.75Z"));
    try t.expectEqual(try parse("@951782400"), try parse("2000-02-29"));
    try t.expectEqual(try parse("2000-02-29"), try fromRtc(abi.posix.RtcTime.fromNs(951782400000000000)));
    for ([_][]const u8{ "", "@", "@-", "@+1.", "@1.0000000000", "@1_2", "@253402300800", "2100-02-29", "2001-01-01T", "2001-01-01T24:00:00", "1980-01-01T17:12:00Zx" }) |s|
        try t.expectError(error.InvalidTime, parse(s));
}

test "UTC display is bounded and independent of the host locale" {
    const t = std.testing;
    var buf: [192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const ts = try parse("2000-02-29T08:09:10.00002Z");
    try render(&w, ts, "%a %b %F %T.%N %Z %j %w %u %%");
    try t.expectEqualStrings("Tue Feb 2000-02-29 08:09:10.000020000 UTC 060 2 2 %", w.buffered());
    try t.expectError(error.InvalidFormat, render(&w, ts, "%"));
    try t.expectError(error.InvalidFormat, render(&w, ts, "%?"));
    var small: std.Io.Writer = .fixed(buf[0..9]);
    try t.expectError(error.WriteFailed, render(&small, ts, "%F"));
}
