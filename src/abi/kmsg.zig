//! Layer 0 Linux system log actions and /dev/kmsg wire records. Parsers
//! accept unaligned slices and borrow their input. No allocation or I/O.

const std = @import("std");

/// Numeric operation for the Linux syslog system call.
pub const Action = enum(u32) {
    close = 0,
    open = 1,
    read = 2,
    read_all = 3,
    read_clear = 4,
    clear = 5,
    console_off = 6,
    console_on = 7,
    console_level = 8,
    size_unread = 9,
    size_buffer = 10,
};

/// Maximum amount of escaped text retained in one entry.
pub const text_limit = 960;
/// Enough for either header, maximum text and one newline.
pub const record_limit = 1024;
/// Reserved marker for records sent by userspace without a facility.
pub const user_facility: u16 = 1;
/// Default priority LOG_USER | LOG_WARNING.
pub const user_priority: u16 = (user_facility << 3) | 4;

/// Borrowed record returned by a single read on the character device.
pub const Message = struct {
    priority: u16,
    sequence: u64,
    micros: u64,
    flags: []const u8,
    text: []const u8,

    /// Return the low three syslog severity bits.
    pub fn level(self: Message) u3 {
        return @truncate(self.priority);
    }

    /// Return the facility. Zero identifies a kernel message.
    pub fn facility(self: Message) u8 {
        return @intCast(self.priority >> 3);
    }
};

fn decimal(comptime T: type, input: []const u8) error{BadRecord}!T {
    if (input.len == 0) return error.BadRecord;
    for (input) |c| if (!std.ascii.isDigit(c)) return error.BadRecord;
    return std.fmt.parseInt(T, input, 10) catch error.BadRecord;
}

/// Parse the four standard fields. Skip future header fields and leave
/// the escaped text untouched, including any embedded semicolons.
pub fn parse(bytes: []const u8) error{BadRecord}!Message {
    const sep = std.mem.indexOfScalar(u8, bytes, ';') orelse return error.BadRecord;
    const body = bytes[sep + 1 ..];
    const end = std.mem.indexOfScalar(u8, body, '\n') orelse return error.BadRecord;
    if (body[body.len - 1] != '\n') return error.BadRecord;
    var fields = std.mem.splitScalar(u8, bytes[0..sep], ',');
    const pri = try decimal(u16, fields.next() orelse return error.BadRecord);
    if (pri > 2047) return error.BadRecord;
    const seq = try decimal(u64, fields.next() orelse return error.BadRecord);
    const stamp = try decimal(u64, fields.next() orelse return error.BadRecord);
    const flags = fields.next() orelse return error.BadRecord;
    if (flags.len == 0) return error.BadRecord;
    return .{ .priority = pri, .sequence = seq, .micros = stamp, .flags = flags, .text = body[0..end] };
}

/// Strip one optional decimal priority prefix. Facility zero is reserved
/// to the kernel. Malformed prefixes remain ordinary message text.
pub fn userMessage(bytes: []const u8) struct { priority: u16, text: []const u8 } {
    const raw = if (std.mem.endsWith(u8, bytes, "\n")) bytes[0 .. bytes.len - 1] else bytes;
    if (raw.len >= 3 and raw[0] == '<') {
        if (std.mem.indexOfScalar(u8, raw, '>')) |i| {
            const value = decimal(u16, raw[1..i]) catch return .{ .priority = user_priority, .text = raw };
            if (value <= 2047) return .{
                .priority = if (value < 8) value | (user_facility << 3) else value,
                .text = raw[i + 1 ..],
            };
        }
    }
    return .{ .priority = user_priority, .text = raw };
}

test "log headers preserve extensions, flags and escaped text" {
    const t = std.testing;
    const msg = try parse("134,18446744073709551615,2345678,c,extension;boot;\\x00\n KEY=sample\n");
    try t.expectEqual(16, msg.facility());
    try t.expectEqual(6, msg.level());
    try t.expectEqual(std.math.maxInt(u64), msg.sequence);
    try t.expectEqual(2345678, msg.micros);
    try t.expectEqualStrings("c", msg.flags);
    try t.expectEqualStrings("boot;\\x00", msg.text);
    for ([_][]const u8{ "", "5,1,2,-;", "1,1,2;missing\n", "2048,1,2,-;bad\n", "0,-2,3,-;x\n", "0,0,0,;x\n", "0,0,0,-;abc" }) |bad|
        try t.expectError(error.BadRecord, parse(bad));
}

test "userspace log priority cannot claim the kernel facility" {
    const t = std.testing;
    for (0..8) |level| {
        var text: [16]u8 = undefined;
        const m = userMessage(try std.fmt.bufPrint(&text, "<{d}>hi\n", .{level}));
        try t.expectEqual(8 + level, m.priority);
        try t.expectEqualStrings("hi", m.text);
    }
    try t.expectEqual(190, userMessage("<190>x").priority);
    for ([_][]const u8{ "<>x", "<2048>x", "<-1>x", "<1_2>test", "x", "" }) |raw| {
        const m = userMessage(raw);
        try t.expectEqual(user_priority, m.priority);
        try t.expectEqualStrings(raw, m.text);
    }
}
