//! Host-side serial dialogue for the four-hart guest. Match each marker
//! once across arbitrary read boundaries and send no unsolicited input.

const std = @import("std");
const Step = struct {
    expect: []const u8,
    send: []const u8 = "",
};

const prompt = "cater:/$ ";
const steps = [_]Step{
    .{ .expect = "[TTY] line ready", .send = "ac\x7fb\n" },
    .{ .expect = "[TTY] eof ready", .send = "\x04" },
    .{ .expect = "[TTY] binary ready", .send = "\x03\x00\x7f" },
    .{ .expect = "[TTY] interbyte ready", .send = "z" },
    .{ .expect = "[TTY] flush ready", .send = "p" },
    .{ .expect = "[TTY] start shell" },
    .{ .expect = prompt, .send = "echo discard\x03" },
    .{ .expect = "^C" },
    .{ .expect = prompt, .send = "utest --terminal-worker | cat\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "jobs\n" },
    .{ .expect = "jobs\r\n[1] Stopped" },
    .{ .expect = prompt, .send = "bg %1\n" },
    .{ .expect = "[1] Running" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg %1\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x03" },
    .{ .expect = "terminated by signal 2" },
    .{ .expect = prompt, .send = "timeout -g 15 utest --terminal-worker\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x1c" },
    .{ .expect = prompt, .send = "time -v utest --terminal-worker\n" },
    .{ .expect = "[TTY] worker ready", .send = "\x1a" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "fg\n" },
    .{ .expect = "[1] Foreground", .send = "okay\n" },
    .{ .expect = "[TTY] worker resumed", .send = "\x03" },
    .{ .expect = "exit 130" },
    .{ .expect = prompt, .send = "busybox sleep 90 &\n" },
    .{ .expect = "busybox sleep 90 &\r\n[1] Running" },
    .{ .expect = prompt, .send = "kill -STOP %1\n" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Stopped" },
    .{ .expect = prompt, .send = "bg\n" },
    .{ .expect = "[1] Running" },
    .{ .expect = prompt, .send = "kill %1\n" },
    .{ .expect = prompt, .send = "wait %1\n" },
    .{ .expect = "[1] Done" },
    .{ .expect = prompt, .send = "echo 'a&b' | cat\n" },
    .{ .expect = "\r\na&b\r\n" },
    .{ .expect = prompt, .send = "\x04" },
};

/// Each run owns one cursor into its accumulated boot transcript.
pub const Script = struct {
    index: usize = 0,
    cursor: usize = 0,

    /// Advance through consecutive output markers until input is needed.
    /// Retain only the possible partial match for the next read.
    pub fn next(self: *Script, output: []const u8) ?[]const u8 {
        while (self.index < steps.len) {
            const step = steps[self.index];
            const found = std.mem.indexOf(u8, output[self.cursor..], step.expect) orelse {
                self.cursor = @max(self.cursor, output.len -| (step.expect.len - 1));
                return null;
            };
            self.cursor += found + step.expect.len;
            self.index += 1;
            if (step.send.len != 0) return step.send;
        }
        return null;
    }

    /// Report the first missing prompt if a test boot stalls or exits.
    pub fn missing(self: *const Script) ?[]const u8 {
        return if (self.index < steps.len) steps[self.index].expect else null;
    }
};

test "serial dialogue preserves prefixes and never sends a command twice" {
    const t = std.testing;
    var script: Script = .{};
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(t.allocator);
    try output.appendSlice(t.allocator, "old " ++ prompt ++ "[TTY] worker ready\n");
    try t.expect(script.next(output.items) == null);
    for (steps) |step| {
        for (step.expect, 0..) |byte, i| {
            try output.append(t.allocator, byte);
            const input = script.next(output.items);
            if (i + 1 == step.expect.len and step.send.len != 0) {
                try t.expectEqualStrings(step.send, input.?);
            } else try t.expect(input == null);
            try t.expect(script.next(output.items) == null);
        }
    }
    try t.expect(script.missing() == null);
}

test "serial dialogue consumes coalesced reports only in order" {
    const t = std.testing;
    var script: Script = .{};
    try t.expectEqualStrings(steps[0].send, script.next("stale [TTY] eof ready [TTY] line ready [TTY] eof ready").?);
    try t.expectEqualStrings(steps[1].send, script.next("stale [TTY] eof ready [TTY] line ready [TTY] eof ready").?);
    try t.expectEqualStrings(steps[2].expect, script.missing().?);
}
