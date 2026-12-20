//! Layer 4 Linux select set conversion. Values are syscall-local snapshots.
//! No pointers to user memory or mutable file state are retained here.

const std = @import("std");
const p = @import("../abi/posix.zig");

/// Verify the supplied words and extract the one supported by the live
/// descriptor table. Bits above nfds in the last word are ignored.
pub fn checkedWord(words: []const u64, nfds: usize) !u64 {
    if (nfds == 0) return 0;
    const last_mask = @as(u64, std.math.maxInt(u64)) >> @as(u6, @truncate(0 -% nfds));
    for (words, 0..) |word, i| {
        if (i == 0) continue;
        const mask = if (i + 1 == words.len) last_mask else std.math.maxInt(u64);
        if (word & mask != 0) return error.BadFd;
    }
    return words[0] & if (words.len == 1) last_mask else std.math.maxInt(u64);
}

const directions = [_]u16{ p.POLLIN, p.POLLOUT, p.POLLPRI };

/// Compact three sets into a single descriptor scan.
pub fn prepare(words: [3]u64, storage: *[64]p.PollFd) []p.PollFd {
    var mask = words[0] | words[1] | words[2];
    var count: usize = 0;
    while (mask != 0) : (mask &= mask - 1) {
        const fd: u6 = @intCast(@ctz(mask));
        const bit = @as(u64, 1) << fd;
        var item = p.PollFd{ .fd = fd };
        for (directions, words) |direction, set| {
            if (set & bit != 0) item.events |= direction;
        }
        storage[count] = item;
        count += 1;
    }
    return storage[0..count];
}

/// Convert poll's unconditional error and hangup bits to select's
/// requested directions. An invalid file invalidates the entire call.
pub fn result(item: p.PollFd, ready: u16) !u16 {
    if (ready & p.POLLNVAL != 0) return error.BadFd;
    var bits = ready & p.POLLPRI;
    if (ready & (p.POLLIN | p.POLLERR | p.POLLHUP) != 0) bits |= p.POLLIN;
    if (ready & (p.POLLOUT | p.POLLERR) != 0) bits |= p.POLLOUT;
    return bits & item.events;
}

/// Expand the selected directions into the three output words.
pub fn output(items: []const p.PollFd) [3]u64 {
    var words: [3]u64 = @splat(0);
    for (items) |item| {
        const bit = @as(u64, 1) << @intCast(item.fd);
        for (&words, directions) |*word, direction| {
            if (item.revents & direction != 0) word.* |= bit;
        }
    }
    return words;
}

test "select bounds admit large empty libc sets and mask the last word" {
    const t = std.testing;
    try t.expectEqual(0, try checkedWord(&.{}, 0));
    try t.expectEqual(3, try checkedWord(&.{15}, 2));
    try t.expectEqual(0x8000000000000000, try checkedWord(&.{0x8000000000000000}, 64));
    try t.expectEqual(4, try checkedWord(&.{ 4, 2 }, 65));
    try t.expectError(error.BadFd, checkedWord(&.{ 4, 2 }, 66));
    try t.expectError(error.BadFd, checkedWord(&.{ 4, 1, 0 }, 129));
}

test "select scans an fd once and reports error and hangup in distinct sets" {
    const t = std.testing;
    var storage: [64]p.PollFd = undefined;
    const high = @as(u64, 1) << 63;
    const items = prepare(.{ 3, 3 | high, 1 | high }, &storage);
    try t.expectEqual(3, items.len);
    try t.expectEqual(63, items[2].fd);
    items[0].revents = try result(items[0], p.POLLERR);
    items[1].revents = try result(items[1], p.POLLHUP);
    items[2].revents = try result(items[2], p.POLLPRI | p.POLLIN);
    try t.expectEqual([3]u64{ 3, 1, high }, output(items));
    try t.expectError(error.BadFd, result(items[1], p.POLLNVAL));
}
