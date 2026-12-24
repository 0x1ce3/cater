//! Userspace syslog framing. All returned slices borrow the datagram.
//! Untrusted payloads stay on one physical line even with control bytes.
//! Kernel forwarding budgets for escaping performed by the device.

const std = @import("std");
const k = @import("cater_abi").kmsg;

fn escaped(byte: u8) bool {
    return byte < ' ' or byte > '~' or byte == '\\';
}

/// Split one datagram. Embedded NULs are data, not additional records.
pub fn parse(packet: []const u8) struct { pri: u16, text: []const u8 } {
    const parsed = k.userMessage(std.mem.trimEnd(u8, packet, "\r\n\x00"));
    return .{ .pri = parsed.priority, .text = parsed.text };
}

/// Encode an untrusted payload after its verified sender prefix.
pub fn write(w: *std.Io.Writer, bytes: []const u8) !void {
    const hex = "0123456789abcdef";
    for (bytes) |c| {
        if (escaped(c)) {
            try w.writeAll(&.{ '\\', 'x', hex[c >> 4], hex[c & 15] });
        } else try w.writeByte(c);
    }
}

/// Reserve six bytes for the maximum decimal prefix and keep a visible
/// marker if a datagram cannot be represented by a single device record.
pub fn forward(w: *std.Io.Writer, bytes: []const u8) !void {
    const marker = " [truncated]";
    if (w.buffered().len + marker.len > k.text_limit - 6) return error.PrefixTooLong;
    const limit = k.text_limit - 6 - w.buffered().len;
    var width: usize = 0;
    var cut: usize = 0;
    for (bytes, 0..) |c, i| {
        width += if (escaped(c)) @as(usize, 4) else 1;
        if (width + marker.len <= limit) cut = i + 1;
        if (width > limit) {
            try w.writeAll(bytes[0..cut]);
            return w.writeAll(marker);
        }
    }
    try w.writeAll(bytes);
}

test "sender data cannot introduce a kernel source or a new file record" {
    const parsed = parse("<3>first\n\x1b\\\x00last\r\n\x00");
    try std.testing.expectEqual(11, parsed.pri);
    var buf: [80]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try write(&w, parsed.text);
    try std.testing.expectEqualStrings("first\\x0a\\x1b\\x5c\\x00last", w.buffered());
    try std.testing.expectEqualStrings("<x>text", parse("<x>text").text);
}

test "kernel forwarding accounts for header length, escaping and the marker" {
    var buf: [k.text_limit]u8 = undefined;
    for ([_]usize{ 228, 229, 4096 }) |n| {
        var w = std.Io.Writer.fixed(&buf);
        const prefix: [42]u8 = @splat('p');
        const payload: [4096]u8 = @splat(0x1b);
        try w.writeAll(&prefix);
        try forward(&w, payload[0..n]);
        const data = w.buffered();
        try std.testing.expectEqual(n > 228, std.mem.endsWith(u8, data, " [truncated]"));
        const length = data.len + std.mem.countScalar(u8, data, 0x1b) * 3;
        try std.testing.expect(length <= k.text_limit - 6);
    }
}
