//! Layer 3 pseudoterminal output ring and Linux packet state. The process
//! lifecycle lock serializes producers, readers and mode transitions.
//! No operation sleeps, allocates or consumes half an expanded newline.

const std = @import("std");
const p = @import("../../abi/posix.zig");
const tty = p.tty;
const capacity = 4096;

/// One bounded transport per pair. Only the master can read output.
pub const Output = struct {
    bytes: [capacity]u8 = undefined,
    head: usize = 0,
    count: usize = 0,
    closed: bool = false,
    stopped: bool = false,
    packet: bool = false,
    control: u8 = 0,

    /// Unoccupied bytes, including space for expanded line endings.
    pub fn free(self: *const Output) usize {
        return capacity - self.count;
    }

    /// Packet notifications have priority over ordinary output.
    pub fn events(self: *const Output) u16 {
        if (self.control != 0) return p.POLLIN | p.POLLPRI;
        return if (self.count != 0) p.POLLIN else 0;
    }

    /// An actual mode transition drops pending status from the old mode.
    pub fn setPacket(self: *Output, enabled: bool) void {
        if (self.packet == enabled) return;
        self.packet = enabled;
        self.control = 0;
    }

    fn flag(self: *Output, add: u8, remove: u8) void {
        if (self.packet) self.control = (self.control & ~remove) | add;
    }

    /// Report the most recent stop or start transition.
    pub fn stop(self: *Output, value: bool) void {
        if (value == self.stopped) return;
        self.stopped = value;
        if (value)
            self.flag(tty.TIOCPKT_STOP, tty.TIOCPKT_START)
        else
            self.flag(tty.TIOCPKT_START, tty.TIOCPKT_STOP);
    }

    fn defaultFlow(modes: *const tty.Termios) bool {
        return modes.iflag & tty.IXON != 0 and modes.cc[tty.VSTART] == 17 and modes.cc[tty.VSTOP] == 19;
    }

    /// Resume suspended writers when software flow control is disabled.
    pub fn configure(self: *Output, old: *const tty.Termios, new: *const tty.Termios) void {
        if (old.iflag & tty.IXON != 0 and new.iflag & tty.IXON == 0) self.stop(false);
        if (defaultFlow(old) == defaultFlow(new)) return;
        if (defaultFlow(new))
            self.flag(tty.TIOCPKT_DOSTOP, tty.TIOCPKT_NOSTOP)
        else
            self.flag(tty.TIOCPKT_NOSTOP, tty.TIOCPKT_DOSTOP);
    }

    /// Notify input flushes even when the output queue is unaffected.
    pub fn flush(self: *Output, input: bool, output: bool) void {
        if (input) self.flag(tty.TIOCPKT_FLUSHREAD, 0);
        if (output) {
            self.head = 0;
            self.count = 0;
            self.flag(tty.TIOCPKT_FLUSHWRITE, 0);
        }
    }

    fn push(self: *Output, byte: u8) void {
        self.bytes[(self.head + self.count) % capacity] = byte;
        self.count += 1;
    }

    /// Return input bytes consumed. Echo shares this ring with slave writes.
    pub fn append(self: *Output, src: []const u8, expand: bool) usize {
        for (src, 0..) |byte, i| {
            if (expand and byte == '\n') {
                if (self.free() < 2) return i;
                self.push('\r');
            } else if (self.free() == 0) return i;
            self.push(byte);
        }
        return src.len;
    }

    /// Never send a data marker alone unless the buffer has just one byte.
    pub fn take(self: *Output, dst: []u8) usize {
        if (dst.len == 0) return 0;
        if (self.control != 0) {
            dst[0] = self.control;
            self.control = 0;
            return 1;
        }
        if (self.count == 0) return 0;
        const prefix: usize = @intFromBool(self.packet);
        if (self.packet) dst[0] = tty.TIOCPKT_DATA;
        const n = @min(self.count, dst.len - prefix);
        const first = @min(n, capacity - self.head);
        @memcpy(dst[prefix..][0..first], self.bytes[self.head..][0..first]);
        @memcpy(dst[prefix + first ..][0 .. n - first], self.bytes[0 .. n - first]);
        self.head = (self.head + n) % capacity;
        self.count -= n;
        return prefix + n;
    }
};

test "output expansion at capacity is atomic across a ring wrap" {
    var out: Output = .{};
    const data: [capacity - 1]u8 = @splat('x');
    try std.testing.expectEqual(data.len, out.append(&data, true));
    try std.testing.expectEqual(0, out.append("\n", true));
    var buf: [capacity]u8 = undefined;
    try std.testing.expectEqual(data.len, out.take(&buf));
    try std.testing.expectEqualSlices(u8, &data, buf[0..data.len]);
    try std.testing.expectEqual(2, out.append("\na", true));
    try std.testing.expectEqualStrings("\r\na", buf[0..out.take(&buf)]);
    try std.testing.expectEqual(0, out.events());
}

test "packet status precedes payload and coalesces contradictory transitions" {
    var out: Output = .{};
    var buf: [5]u8 = undefined;
    out.setPacket(true);
    try std.testing.expectEqual(4, out.append("test", false));
    out.stop(true);
    out.stop(false);
    out.flush(true, false);
    try std.testing.expectEqual(p.POLLIN | p.POLLPRI, out.events());
    try std.testing.expectEqual(1, out.take(&buf));
    try std.testing.expectEqual(tty.TIOCPKT_START | tty.TIOCPKT_FLUSHREAD, buf[0]);
    try std.testing.expectEqual(p.POLLIN, out.events());
    try std.testing.expectEqual(1, out.take(buf[0..1]));
    try std.testing.expectEqual(4, out.count);
    try std.testing.expectEqualStrings("\x00test", buf[0..out.take(&buf)]);
    out.configure(&.{}, &.{ .iflag = tty.IXON });
    try std.testing.expectEqual(tty.TIOCPKT_DOSTOP, out.control);
    out.stop(true);
    out.configure(&.{ .iflag = tty.IXON }, &.{});
    try std.testing.expect(!out.stopped);
    try std.testing.expectEqual(tty.TIOCPKT_NOSTOP | tty.TIOCPKT_START, out.control);
    out.setPacket(false);
    try std.testing.expectEqual(0, out.events());
}
