//! Userspace /proc/locks decoding. A stream owns one unfinished row.
//! The caller holds the source descriptor and may feed arbitrary chunks.

const std = @import("std");
const mem = std.mem;
const eq = mem.eql;

/// Linux lock classes with distinct lifetime and conflict rules.
pub const Kind = enum { POSIX, OFDLCK, FLOCK };
/// Read locks can coexist with other read locks.
pub const Mode = enum { READ, WRITE };

fn decimal(comptime T: type, field: []const u8) !T {
    if (field.len == 0) return error.BadRow;
    for (field) |c| if (!std.ascii.isDigit(c)) return error.BadRow;
    return std.fmt.parseInt(T, field, 10) catch error.BadRow;
}

/// One grant or blocked request. A waiter refers to its blocker by id.
pub const Row = struct {
    id: u32,
    waiting: bool,
    kind: Kind,
    mode: Mode,
    pid: i32,
    ino: u64,
    first: u64,
    last: ?u64,

    /// Decode one Cater record. EOF means through future file growth.
    pub fn parse(line: []const u8) !Row {
        var tokens = mem.tokenizeAny(u8, line, " \t\n");
        const prefix = tokens.next() orelse return error.BadRow;
        if (prefix[prefix.len - 1] != ':') return error.BadRow;
        const id = try decimal(u32, prefix[0 .. prefix.len - 1]);
        if (id == 0) return error.BadRow;
        var name = tokens.next() orelse return error.BadRow;
        const waiting = eq(u8, name, "->");
        if (waiting) name = tokens.next() orelse return error.BadRow;
        const kind = std.meta.stringToEnum(Kind, name) orelse return error.BadRow;
        if (!eq(u8, tokens.next() orelse return error.BadRow, "ADVISORY")) return error.BadRow;
        const mode = std.meta.stringToEnum(Mode, tokens.next() orelse return error.BadRow) orelse return error.BadRow;
        const owner = tokens.next() orelse return error.BadRow;
        const pid: i32 = if (eq(u8, owner, "-1")) -1 else try decimal(i32, owner);
        if ((kind == .OFDLCK) != (pid == -1)) return error.BadRow;
        const file = tokens.next() orelse return error.BadRow;
        if (!mem.startsWith(u8, file, "00:00:")) return error.BadRow;
        const ino = try decimal(u64, file[6..]);
        const first = try decimal(u64, tokens.next() orelse return error.BadRow);
        const end = tokens.next() orelse return error.BadRow;
        const last = if (eq(u8, end, "EOF")) null else try decimal(u64, end);
        if (tokens.next() != null or first > std.math.maxInt(i64)) return error.BadRow;
        if (last) |n| if (n < first or n > std.math.maxInt(i64)) return error.BadRow;
        return .{ .id = id, .waiting = waiting, .kind = kind, .mode = mode, .pid = pid, .ino = ino, .first = first, .last = last };
    }
};

/// Fixed storage for rows spanning adjacent reads.
pub const Stream = struct {
    buffer: [128]u8 = undefined,
    used: usize = 0,

    /// Consume one byte. A newline either yields a complete row or fails.
    pub fn feed(self: *Stream, c: u8) !?Row {
        if (c == '\n') {
            defer self.used = 0;
            return try Row.parse(self.buffer[0..self.used]);
        }
        if (self.used == self.buffer.len) return error.BadRow;
        self.buffer[self.used] = c;
        self.used += 1;
        return null;
    }

    /// Reject a partial last record.
    pub fn finish(self: *const Stream) !void {
        if (self.used != 0) return error.BadRow;
    }
};

test "mixed grants and requests decode without retaining the input" {
    const t = std.testing;
    const lines = "1: FLOCK ADVISORY WRITE 5 00:00:42 0 EOF\n" ++
        "1: -> FLOCK ADVISORY READ 8 00:00:42 0 EOF\n" ++
        "2: OFDLCK ADVISORY READ -1 00:00:18446744073709551615 7 23\n";
    var stream: Stream = .{};
    var next: usize = 0;
    for (lines) |c| {
        const row = try stream.feed(c) orelse continue;
        try t.expectEqual(next == 1, row.waiting);
        try t.expectEqual(next == 2, row.kind == .OFDLCK);
        if (next == 2) {
            try t.expectEqual(-1, row.pid);
            try t.expectEqual(std.math.maxInt(u64), row.ino);
            try t.expectEqual(23, row.last.?);
        } else {
            try t.expectEqual(1, row.id);
            try t.expect(row.last == null);
        }
        next += 1;
    }
    try stream.finish();
    try t.expectEqual(3, next);
}

test "invalid, truncated and oversized lock rows fail" {
    const t = std.testing;
    for ([_][]const u8{
        "",                                                              "x: POSIX ADVISORY READ 3 00:00:7 0 EOF",
        "1: POSIX ADVISORY READ 1 00:00:2 1 0",                          "1: OFDLCK ADVISORY READ 4 00:00:7 0 EOF",
        "1: POSIX ADVISORY WRITE 4 00:00:7 0 EOF junk",                  "1: -> POSIX ADVISORY WRITE 4 00:00:7 0",
        "1: -> POSIX ADVISORY WRITE 4 00:00:18446744073709551616 0 EOF",
    }) |line| try t.expectError(error.BadRow, Row.parse(line));
    var stream: Stream = .{};
    for (0..128) |_| _ = try stream.feed('1');
    try t.expectError(error.BadRow, stream.feed('1'));
    try t.expectError(error.BadRow, stream.finish());
}
