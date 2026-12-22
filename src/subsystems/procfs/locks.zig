//! Layer 3 procfs lock reporting. Format a retained numeric snapshot after
//! releasing the registry lock. Never print a kernel ownership token.

const std = @import("std");
const advisory = @import("../vfs/advisory.zig");
const state = @import("../vfs/lock_state.zig");
const Writer = std.Io.Writer;

/// The longest possible row has three 20-digit values and one signed PID.
pub const capacity = (advisory.capacity + advisory.max_waiters) * 128;

/// Attach a waiter to the first conflicting grant, even when a read lock
/// has multiple owners. A concurrent wake may already have removed it.
pub fn render(allocator: std.mem.Allocator, w: *Writer) !void {
    const snap = try allocator.create(advisory.Snapshot);
    defer allocator.destroy(snap);
    snap.collect();
    var included = std.bit_set.Static(advisory.max_waiters).empty;
    for (snap.granted[0..snap.held], 1..) |held, index| {
        try row(w, index, false, held);
        for (snap.waiting[0..snap.pending], 0..) |req, i| {
            if (!included.isSet(i) and req.conflicts(held)) {
                try row(w, index, true, req);
                included.set(i);
            }
        }
    }
}

fn row(w: *Writer, index: usize, waiting: bool, item: state.Record) !void {
    const kind: []const u8 = switch (item.owner.kind) {
        .flock => "FLOCK",
        .posix => "POSIX",
        .ofd => "OFDLCK",
    };
    // st_dev is zero. Each filesystem obtains inode numbers from the same
    // kernel allocator. The pair thus identifies an open file after rename.
    try w.print("{d}: {s}{s} ADVISORY {s} {d} 00:00:{d} {d} ", .{
        index,             if (waiting) "-> " else "", kind,             if (item.mode == .read) "READ" else "WRITE",
        item.visiblePid(), item.ino,                   item.range.first,
    });
    if (item.range.last == state.eof) try w.writeAll("EOF\n") else try w.print("{d}\n", .{item.range.last});
}

test "lock rows bound all columns and never include the owner token" {
    const t = std.testing;
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    const item = state.Record{ .ino = 42, .owner = .{ .kind = .ofd, .key = 333333, .pid = 77 }, .mode = .write, .range = .{ .first = 31 } };
    try row(&w, 2, true, item);
    try t.expectEqualStrings("2: -> OFDLCK ADVISORY WRITE -1 00:00:42 31 EOF\n", w.buffered());
    w = .fixed(&buf);
    try row(&w, advisory.capacity, true, .{
        .ino = std.math.maxInt(u64),
        .owner = .{ .kind = .posix, .key = 0, .pid = std.math.maxInt(i32) },
        .range = .{ .first = state.eof - 2, .last = state.eof - 1 },
        .mode = .write,
    });
    try t.expect(w.buffered().len < buf.len);
}
