//! Userspace taskset syntax. Parse CPU lists and hexadecimal masks
//! without allocation. Reject overflow before constructing any shift.

const std = @import("std");
const mem = std.mem;

fn decimal(text: []const u8) !u32 {
    if (text.len == 0) return error.Usage;
    for (text) |c| if (!std.ascii.isDigit(c)) return error.Usage;
    return std.fmt.parseInt(u32, text, 10) catch error.Usage;
}

fn cpu(text: []const u8) !u32 {
    const value = try decimal(text);
    if (value >= 64) return error.Usage;
    return value;
}

/// TID zero selects the calling task.
pub fn task(text: []const u8) !u32 {
    const tid = try decimal(text);
    if (tid > std.math.maxInt(i32)) return error.Usage;
    return tid;
}

/// Parse 0,2-5,8-12:2 into an allowed set.
pub fn list(text: []const u8) !u64 {
    var result: u64 = 0;
    var items = mem.splitScalar(u8, text, ',');
    while (items.next()) |item| {
        const dash = mem.indexOfScalar(u8, item, '-') orelse {
            result |= @as(u64, 1) << @intCast(try cpu(item));
            continue;
        };
        const first = try cpu(item[0..dash]);
        const end = mem.indexOfScalar(u8, item, ':') orelse item.len;
        if (end <= dash + 1) return error.Usage;
        const last = try cpu(item[dash + 1 .. end]);
        const step = if (end < item.len) try decimal(item[end + 1 ..]) else 1;
        if (first > last or step == 0 or step > 64) return error.Usage;
        var i = first;
        while (i <= last) : (i += step) result |= @as(u64, 1) << @intCast(i);
    }
    return result;
}

/// Parse a nonempty 64-bit hexadecimal mask with an optional 0x prefix.
pub fn hex(text: []const u8) !u64 {
    const digits = if (mem.startsWith(u8, text, "0x") or mem.startsWith(u8, text, "0X")) text[2..] else text;
    if (digits.len == 0) return error.Usage;
    for (digits) |c| if (!std.ascii.isHex(c)) return error.Usage;
    const mask = std.fmt.parseInt(u64, digits, 16) catch return error.Usage;
    if (mask == 0) return error.Usage;
    return mask;
}

test "taskset accepts sparse ranges, strides, duplicates and CPU 63" {
    const t = std.testing;
    try t.expectEqual(0x800000000000153d, try list("0,2-5,5,8-12:2,63"));
    try t.expectEqual(try hex("0Xff"), try list("0-7"));
    try t.expectEqual(std.math.maxInt(u64), try list("0-63"));
    try t.expectEqual(0x102, try hex("102"));
    try t.expectEqual(2147483647, try task("2147483647"));
}

test "taskset rejects malformed ranges and CPU, mask or PID overflow" {
    const t = std.testing;
    for ([_][]const u8{ "", "0,", ",2", "0,,1", "-1", "64", "5-1", "1-64", "2:3", "2-3:0", "0-1:", "1:3-4", "1-2:3:4", "2-3-4", "1-3:4294967295" }) |value|
        try t.expectError(error.Usage, list(value));
    for ([_][]const u8{ "", "0", "0x", "0x0", "-2", "0x1g", "_f", "10000000000000000" }) |value|
        try t.expectError(error.Usage, hex(value));
    try t.expectError(error.Usage, task("2147483648"));
}
