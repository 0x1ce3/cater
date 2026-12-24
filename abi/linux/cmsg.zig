//! Layer 0 Linux 64-bit ancillary message layout for kernel and userspace.
//! Buffers may be unaligned. Readers borrow immutable bytes and writers
//! require exclusive access to the supplied slice, including alignment gaps.

const std = @import("std");
const mem = std.mem;

/// Linux cmsghdr. The recorded length excludes trailing alignment bytes.
pub const Header = extern struct {
    cmsg_len: u64,
    cmsg_level: i32,
    cmsg_type: i32,
};

const header_size = @sizeOf(Header);
comptime {
    std.debug.assert(header_size == 16 and @offsetOf(Header, "cmsg_type") == 12);
}

/// Capacity for an aligned record carrying a value of type T.
pub fn space(comptime T: type) usize {
    return header_size + std.mem.alignForward(usize, @sizeOf(T), 8);
}

/// A control record whose data is valid for the lifetime of the input.
pub const Record = struct {
    level: i32,
    kind: i32,
    data: []const u8,

    /// Copy a fixed-size wire value without assuming natural alignment.
    pub fn value(self: Record, comptime T: type) error{InvalidArgument}!T {
        if (self.data.len != @sizeOf(T)) return error.InvalidArgument;
        return mem.bytesToValue(T, self.data[0..@sizeOf(T)]);
    }
};

/// Visits headers in order. A final record can omit any tail padding.
pub const Reader = struct {
    remaining: []const u8,

    /// Reject invalid lengths before any offset arithmetic or data access.
    pub fn next(self: *Reader) error{InvalidArgument}!?Record {
        const bytes = self.remaining;
        if (bytes.len == 0) return null;
        if (bytes.len < header_size) return error.InvalidArgument;
        const header = mem.bytesToValue(Header, bytes[0..header_size]);
        const len = header.cmsg_len;
        if (len < header_size or len > bytes.len) return error.InvalidArgument;
        const tail = bytes[len..];
        const skip = @min(tail.len, (0 -% len) & 7);
        self.remaining = tail[skip..];
        return .{ .level = header.cmsg_level, .kind = header.cmsg_type, .data = bytes[header_size..len] };
    }
};

/// A bounded encoder. A short final record advertises only the bytes copied.
pub const Writer = struct {
    bytes: []u8,
    used: usize = 0,
    truncated: bool = false,

    /// Append a record without ever publishing a partial header or stale padding.
    pub fn append(self: *Writer, level: i32, kind: i32, data: []const u8) void {
        if (self.truncated) return;
        const out = self.bytes[self.used..];
        if (out.len < header_size) {
            self.truncated = true;
            return;
        }
        const size = @min(out.len - header_size, data.len);
        const len = header_size + size;
        const header = Header{ .cmsg_len = len, .cmsg_level = level, .cmsg_type = kind };
        @memcpy(out[0..header_size], mem.asBytes(&header));
        @memcpy(out[header_size..len], data[0..size]);
        const padding = @min(out.len - len, (0 -% len) & 7);
        @memset(out[len..][0..padding], 0);
        self.used += len + padding;
        self.truncated = size != data.len;
    }
};

test "control records preserve unaligned values and bound every truncation point" {
    const t = std.testing;
    try t.expectEqual(24, space(i32));
    var bytes: [50]u8 = undefined;
    for (0..49) |n| {
        @memset(&bytes, 0xab);
        var writer = Writer{ .bytes = bytes[1..][0..n] };
        const number: i32 = 0x1234;
        writer.append(0, 2, mem.asBytes(&number));
        writer.append(0, 1, "x");
        try t.expectEqual(n < 41, writer.truncated);
        try t.expectEqual(if (n < 16) @as(usize, 0) else if (n < 40) @min(n, 24) else n, writer.used);
        try t.expectEqual(0xab, bytes[n + 1]);
        var reader = Reader{ .remaining = writer.bytes[0..writer.used] };
        if (n >= 16) {
            const first = (try reader.next()).?;
            try t.expectEqual(2, first.kind);
            if (n >= 20) try t.expectEqual(number, try first.value(i32)) else try t.expectError(error.InvalidArgument, first.value(i32));
            if (n >= 24) try t.expectEqualSlices(u8, &@as([4]u8, @splat(0)), bytes[21..25]);
        }
        if (n >= 40) {
            const last = (try reader.next()).?;
            try t.expectEqualSlices(u8, if (n == 40) "" else "x", last.data);
        }
        try t.expect(try reader.next() == null);
    }
}

test "control reader rejects incomplete headers and oversized lengths without wrapping" {
    for ([_]u64{ 0, 15, 17, std.math.maxInt(u64) }) |bad| {
        const header = Header{ .cmsg_len = bad, .cmsg_level = 0, .cmsg_type = 2 };
        var reader = Reader{ .remaining = mem.asBytes(&header) };
        try std.testing.expectError(error.InvalidArgument, reader.next());
    }
    var reader = Reader{ .remaining = "short" };
    try std.testing.expectError(error.InvalidArgument, reader.next());
}
