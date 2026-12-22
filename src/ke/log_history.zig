//! Layer 1 fixed-capacity diagnostic history. The caller serializes all
//! access. No allocation, user memory or wait queues enter the ring.
//! A consumer can prepare a copy and commit its position after delivery.

const std = @import("std");
const k = @import("../abi/kmsg.zig");

/// Sequence and in-record byte position of a classic syslog reader.
pub const Cursor = struct {
    seq: u64 = 0,
    offset: usize = 0,
};

/// Exclusive upper bound captured before a snapshot leaves the lock.
pub const Window = struct {
    first: u64,
    end: u64,
};

/// Consistent summary for polling, seek operations and diagnostics.
pub const Stats = struct {
    first: u64,
    end: u64,
    cleared: u64,
    unread: usize,
    level: u8,
};

/// Form one printable line. Do not expose boot-time pointers or physical
/// addresses carried by formatted kernel diagnostics on the console.
pub fn encode(dest: []u8, input: []const u8, kernel: bool) error{TooLong}!usize {
    const hex = "0123456789abcdef";
    var at: usize = 0;
    var i: usize = 0;
    while (i < input.len) {
        if (kernel and std.mem.startsWith(u8, input[i..], "0x")) {
            var end = i + 2;
            while (end < input.len and std.ascii.isHex(input[end])) end += 1;
            if (end - i >= 7) {
                const marker = "<address>";
                if (dest.len - at < marker.len) return error.TooLong;
                @memcpy(dest[at..][0..marker.len], marker);
                at += marker.len;
                i = end;
                continue;
            }
        }
        const c = input[i];
        if (c < 0x20 or c > 0x7e or c == '\\') {
            if (dest.len - at < 4) return error.TooLong;
            @memcpy(dest[at..][0..4], &[_]u8{ '\\', 'x', hex[c >> 4], hex[c & 15] });
            at += 4;
        } else {
            if (at == dest.len) return error.TooLong;
            dest[at] = c;
            at += 1;
        }
        i += 1;
    }
    return at;
}

fn digits(value: u64) usize {
    var count: usize = 1;
    var rest = value;
    while (rest >= 10) : (rest /= 10) count += 1;
    return count;
}

const Entry = struct {
    micros: u64,
    priority: u16,
    len: u16,
    text: [k.text_limit]u8,

    fn legacySize(self: *const Entry) usize {
        // <pri>[ssss.micro] text followed by a single newline.
        return 13 + digits(self.priority) + @max(5, digits(self.micros / 1_000_000)) + self.len;
    }

    fn format(self: *const Entry, extended: ?u64, out: *[k.record_limit]u8) usize {
        var w = std.Io.Writer.fixed(out);
        if (extended) |seq| {
            w.print("{d},{d},{d},-;", .{ self.priority, seq, self.micros }) catch unreachable;
        } else {
            w.print("<{d}>[{d:>5}.{d:0>6}] ", .{ self.priority, self.micros / 1_000_000, self.micros % 1_000_000 }) catch unreachable;
        }
        w.writeAll(self.text[0..self.len]) catch unreachable;
        w.writeByte('\n') catch unreachable;
        if (extended == null) std.debug.assert(w.buffered().len == self.legacySize());
        return w.buffered().len;
    }
};

/// Keep sequence numbers independent of physical slots. Neither clearing
/// a snapshot nor advancing the shared cursor changes retained records.
pub fn History(comptime capacity: usize) type {
    if (capacity == 0) @compileError("log history needs a slot");
    return struct {
        const Self = @This();
        entries: [capacity]Entry = undefined,
        end: u64 = 0,
        clear_seq: u64 = 0,
        reader: Cursor = .{},
        unread_bytes: usize = 0,
        level: u8 = 8,
        saved_level: ?u8 = null,

        fn first(self: *const Self) u64 {
            return self.end -| capacity;
        }

        fn slot(self: *const Self, seq: u64) *const Entry {
            return &self.entries[seq % capacity];
        }

        /// Append escaped bytes as one event. Drop the oldest event as
        /// a whole even when it has already been partially consumed.
        pub fn push(self: *Self, priority: u16, stamp: u64, bytes: []const u8) void {
            std.debug.assert(bytes.len <= k.text_limit);
            if (self.end - self.reader.seq == capacity) {
                self.unread_bytes -= self.slot(self.reader.seq).legacySize() - self.reader.offset;
                self.reader = .{ .seq = self.reader.seq + 1 };
            }
            const entry = &self.entries[self.end % capacity];
            entry.priority = priority;
            // CPUs sample time before the output lock. Keep publication
            // order monotonic even if a lower timestamp waited longer.
            entry.micros = if (self.end == 0) stamp else @max(stamp, self.slot(self.end - 1).micros);
            entry.len = @intCast(bytes.len);
            @memcpy(entry.text[0..bytes.len], bytes);
            self.unread_bytes += entry.legacySize();
            self.end += 1;
        }

        /// Report the next available sequence and the shared byte count.
        pub fn stats(self: *const Self) Stats {
            return .{ .first = self.first(), .end = self.end, .cleared = @max(self.first(), self.clear_seq), .unread = self.unread_bytes, .level = self.level };
        }

        /// Mark records through the sampled end as read by snapshot calls.
        pub fn clear(self: *Self, end: u64) void {
            self.clear_seq = @max(self.clear_seq, @min(end, self.end));
        }

        /// Select the newest whole classic records fitting the byte limit.
        pub fn window(self: *const Self, limit: usize) Window {
            var start = self.end;
            var left = limit;
            while (start > @max(self.clear_seq, self.first())) {
                const size = self.slot(start - 1).legacySize();
                if (size > left) break;
                start -= 1;
                left -= size;
            }
            return .{ .first = start, .end = self.end };
        }

        /// Read one retained record. Report an overrun separately from EOF.
        pub fn copy(self: *const Self, seq: u64, extended: bool, out: *[k.record_limit]u8) error{Overrun}!?usize {
            if (seq < self.first()) return error.Overrun;
            if (seq >= self.end) return null;
            return self.slot(seq).format(if (extended) seq else null, out);
        }

        /// Commit a partial shared read only if overwrite did not already
        /// move the reader past the sampled sequence during usercopy.
        pub fn consume(self: *Self, cursor: Cursor, count: usize) void {
            if (cursor.seq != self.reader.seq or cursor.offset != self.reader.offset) return;
            const size = self.slot(cursor.seq).legacySize();
            std.debug.assert(count <= size - cursor.offset);
            self.reader.offset += count;
            self.unread_bytes -= count;
            if (self.reader.offset == size) self.reader = .{ .seq = cursor.seq + 1 };
        }

        /// Apply Linux console thresholds while preserving the setting
        /// that preceded the first of several disable operations.
        pub fn console(self: *Self, action: k.Action, level: u32) error{InvalidArgument}!void {
            switch (action) {
                .console_off => {
                    if (self.saved_level == null) self.saved_level = self.level;
                    self.level = 1;
                },
                .console_on => {
                    if (self.saved_level) |value| self.level = value;
                    self.saved_level = null;
                },
                .console_level => {
                    if (level < 1 or level > 8) return error.InvalidArgument;
                    self.level = @intCast(level);
                    self.saved_level = null;
                },
                else => return error.InvalidArgument,
            }
        }
    };
}

const t = std.testing;

test "diagnostic text escapes controls and conceals kernel addresses" {
    var buf: [80]u8 = undefined;
    const text = "base=0xffffffe000400000\ttag=0x23\n\x00\\";
    const n = try encode(&buf, text, true);
    try t.expectEqualStrings("base=<address>\\x09tag=0x23\\x0a\\x00\\x5c", buf[0..n]);
    try t.expectError(error.TooLong, encode(buf[0 .. n - 1], text, true));
    try t.expectEqualStrings("0x12345", buf[0..try encode(&buf, "0x12345", false)]);
}

test "classic byte accounting, exact fit, partial reader and overrun" {
    var history: History(2) = .{};
    var data: [k.record_limit]u8 = undefined;
    try t.expect(try history.copy(0, true, &data) == null);
    history.push(5, 2000001, "one");
    const size = (try history.copy(0, false, &data)).?;
    try t.expectEqualStrings("<5>[    2.000001] one\n", data[0..size]);
    try t.expectEqual(size, history.stats().unread);
    history.consume(history.reader, 3);
    try t.expectEqual(size - 3, history.stats().unread);
    const old = history.reader;
    history.push(14, 5, "two");
    history.push(6, 7, "three");
    history.consume(old, 2);
    try t.expectError(error.Overrun, history.copy(0, true, &data));
    const a = (try history.copy(1, false, &data)).?;
    const b = (try history.copy(2, false, &data)).?;
    try t.expectEqual(a + b, history.stats().unread);
    try t.expectEqual(1, history.window(a + b).first);
    try t.expectEqual(2, history.window(a + b - 1).first);
    try t.expectEqual(3, history.window(b - 1).first);
    history.consume(history.reader, a);
    history.consume(history.reader, b);
    try t.expectEqual(0, history.stats().unread);
    try t.expectEqual(3, history.reader.seq);
}

test "snapshot clearing excludes later appends and leaves both streams intact" {
    var history: History(3) = .{};
    history.push(9, 0, "a");
    const snapshot = history.window(4096);
    history.push(14, 55, "second");
    history.clear(snapshot.end);
    history.clear(0);
    try t.expectEqual(1, history.window(4096).first);
    try t.expectEqual(0, history.reader.seq);
    var data: [k.record_limit]u8 = undefined;
    const encoded = (try history.copy(1, true, &data)).?;
    const msg = try k.parse(data[0..encoded]);
    try t.expectEqualStrings("second", msg.text);
    try t.expectEqual(55, msg.micros);
    try t.expectEqual(14, msg.priority);
    try t.expectEqual(1, msg.sequence);
    history.push(2047, std.math.maxInt(u64), &(@as([k.text_limit]u8, @splat('z'))));
    try t.expect((try history.copy(2, true, &data)).? <= k.record_limit);
    try t.expect((try history.copy(2, false, &data)).? <= k.record_limit);
}

test "console filtering restores a saved threshold until explicitly replaced" {
    var h: History(1) = .{};
    try t.expectError(error.InvalidArgument, h.console(.console_level, 0));
    try t.expectError(error.InvalidArgument, h.console(.console_level, 9));
    try h.console(.console_level, 5);
    try h.console(.console_off, 0);
    try h.console(.console_off, 0);
    try t.expectEqual(1, h.stats().level);
    try h.console(.console_on, 0);
    try t.expectEqual(5, h.stats().level);
    try h.console(.console_off, 0);
    try h.console(.console_level, 8);
    try h.console(.console_on, 0);
    try t.expectEqual(8, h.stats().level);
}

test "out of order producers preserve monotonic record timestamps even after wrap" {
    var history = History(1){};
    history.push(6, 1000, "first");
    history.push(5, 901, "late");
    var buf: [k.record_limit]u8 = undefined;
    const n = (try history.copy(1, true, &buf)).?;
    const msg = try k.parse(buf[0..n]);
    try t.expectEqual(1000, msg.micros);
    try t.expectEqualStrings("late", msg.text);
}
