//! Userspace tail arguments and line boundaries. All paths borrow argv.
//! Counts are validated before opening files or allocating input buffers.

const std = @import("std");
const mem = std.mem;
const eq = mem.eql;

/// Treat counts as newline-delimited records or individual bytes.
pub const Unit = enum { lines, bytes };
/// Follow an open descriptor or retry a path after rotation.
pub const Follow = enum { none, descriptor, name };
/// One selection applied independently to each input.
pub const Plan = struct {
    unit: Unit = .lines,
    count: u64 = 10,
    from_start: bool = false,
    follow: Follow = .none,
    headers: ?bool = null,
    paths: []const [:0]const u8 = &.{},

    fn number(self: *Plan, unit: Unit, arg: []const u8) !void {
        var value = arg;
        self.unit = unit;
        self.from_start = mem.startsWith(u8, value, "+");
        if (self.from_start or mem.startsWith(u8, value, "-")) value = value[1..];
        var scale: u64 = 1;
        if (unit == .bytes and value.len > 1) {
            scale = switch (value[value.len - 1]) {
                'K', 'k' => 1024,
                'M' => 1024 * 1024,
                'G' => 1024 * 1024 * 1024,
                else => 1,
            };
            if (scale != 1) value = value[0 .. value.len - 1];
        }
        if (value.len == 0) return error.MissingCount;
        for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidCount;
        self.count = try std.math.mul(u64, try std.fmt.parseInt(u64, value, 10), scale);
    }
};

/// Accept both separate and attached counts and the traditional -NUM form.
pub fn parse(args: []const [:0]const u8) !Plan {
    var plan: Plan = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') break;
        if (eq(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (eq(u8, arg, "-f") or eq(u8, arg, "--follow") or eq(u8, arg, "--follow=descriptor")) {
            plan.follow = .descriptor;
        } else if (eq(u8, arg, "-F") or eq(u8, arg, "--follow=name")) {
            plan.follow = .name;
        } else if (eq(u8, arg, "-q") or eq(u8, arg, "--quiet")) {
            plan.headers = false;
        } else if (eq(u8, arg, "-v") or eq(u8, arg, "--verbose")) {
            plan.headers = true;
        } else if (std.ascii.isDigit(arg[1])) {
            try plan.number(.lines, arg[1..]);
        } else if (mem.startsWith(u8, arg, "--lines=") or mem.startsWith(u8, arg, "--bytes=")) {
            try plan.number(if (arg[2] == 'l') .lines else .bytes, arg[8..]);
        } else if (arg[1] == 'n' or arg[1] == 'c' or eq(u8, arg, "--lines") or eq(u8, arg, "--bytes")) {
            const unit: Unit = if (arg[1] == 'n' or eq(u8, arg, "--lines")) .lines else .bytes;
            if (arg[1] != '-' and arg.len > 2) {
                try plan.number(unit, arg[2..]);
            } else {
                i += 1;
                if (i == args.len) return error.MissingCount;
                try plan.number(unit, args[i]);
            }
        } else return error.InvalidOption;
    }
    plan.paths = args[i..];
    if (plan.follow != .none and (plan.paths.len != 1 or eq(u8, plan.paths[0], "-"))) return error.FollowPathRequired;
    return plan;
}

/// Reverse scan across successive file blocks. A final newline ends the
/// last line. It does not introduce an extra empty line at EOF.
pub const Reverse = struct {
    remaining: u64,
    last: bool = true,

    /// Return a block-relative starting byte when the requested line fits.
    pub fn start(self: *Reverse, buf: []const u8) ?usize {
        if (self.remaining == 0) return buf.len;
        var i = buf.len;
        if (i == 0) return null;
        if (self.last and buf[i - 1] == '\n') i -= 1;
        self.last = false;
        while (mem.lastIndexOfScalar(u8, buf[0..i], '\n')) |at| {
            self.remaining -= 1;
            if (self.remaining == 0) return at + 1;
            i = at;
        }
        return null;
    }
};

/// Skip the requested prefix, carrying a partial line into the next read.
pub fn skip(unit: Unit, remaining: *u64, buf: []const u8) []const u8 {
    if (unit == .bytes) {
        const n = @min(remaining.*, buf.len);
        remaining.* -= n;
        return buf[n..];
    }
    var rest = buf;
    while (remaining.* != 0) {
        const at = mem.indexOfScalar(u8, rest, '\n') orelse return "";
        rest = rest[at + 1 ..];
        remaining.* -= 1;
    }
    return rest;
}

test "tail accepts suffix counts, byte multipliers and one-based starts" {
    const t = std.testing;
    const a = try parse(&.{ "tail", "-n", "-2", "-F", "file" });
    try t.expect(a.count == 2 and !a.from_start and a.follow == .name);
    const b = try parse(&.{ "tail", "-c+2K", "-q", "--", "-a", "-" });
    try t.expect(b.unit == .bytes and b.from_start and b.count == 2048 and !b.headers.? and b.paths.len == 2);
    try t.expectEqual(42, (try parse(&.{ "tail", "-42" })).count);
    try t.expectEqual(0, (try parse(&.{ "tail", "--lines=0" })).count);
    try t.expectError(error.InvalidCount, parse(&.{ "tail", "-n1K" }));
    try t.expectError(error.Overflow, parse(&.{ "tail", "--bytes=18446744073709551615G" }));
    try t.expectError(error.FollowPathRequired, parse(&.{ "tail", "-F", "-" }));
    try t.expectError(error.FollowPathRequired, parse(&.{ "tail", "-f", "a", "b" }));
    try t.expectError(error.MissingCount, parse(&.{ "tail", "-c" }));
}

test "reverse tail lines agree with a forward reference at every block cut" {
    const t = std.testing;
    const data = "\nabc\n\nxyz\nq\n";
    for (0..data.len + 1) |end| {
        for (0..8) |count| {
            const bytes = data[0..end];
            const lines = mem.count(u8, bytes, "\n") + @as(usize, @intFromBool(end != 0 and bytes[end - 1] != '\n'));
            var skip_count: u64 = lines -| count;
            const want = skip(.lines, &skip_count, bytes);
            for (0..end + 1) |cut| {
                var scan = Reverse{ .remaining = count };
                const at = if (scan.start(bytes[cut..])) |off| cut + off else scan.start(bytes[0..cut]) orelse 0;
                try t.expectEqualStrings(want, bytes[at..]);
            }
        }
    }
}

test "prefix selection spans byte and line boundaries" {
    const t = std.testing;
    var n: u64 = 2;
    try t.expectEqualStrings("", skip(.lines, &n, "one\nt"));
    try t.expectEqualStrings("three", skip(.lines, &n, "wo\nthree"));
    n = 4;
    try t.expectEqualStrings("", skip(.bytes, &n, "ab"));
    try t.expectEqualStrings("e", skip(.bytes, &n, "cde"));
}
