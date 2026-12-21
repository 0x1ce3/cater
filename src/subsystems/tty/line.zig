//! Layer 3 terminal input discipline. The terminal owner serializes all
//! mutation. This module only transforms bounded byte queues and returns
//! echo and signal requests, without performing I/O or acquiring locks.

const std = @import("std");
const abi = @import("../../abi/posix.zig");
const tty = abi.tty;

const end: u16 = 1 << 8;
const eof: u16 = 1 << 9;
const capacity = 4096;

/// Side effects for one input byte. Echo occurs after releasing queue locks.
pub const Effect = struct {
    signal: u32 = 0,
    wake: bool = false,
    erase: usize = 0,
    echo: [6]u8 = undefined,
    length: usize = 0,

    /// Render a bounded echo. Large word deletions use a cursor movement
    /// so a single interrupt never emits thousands of backspace sequences.
    pub fn render(self: *const Effect, scratch: *[96]u8) []const u8 {
        if (self.erase == 0) return self.echo[0..self.length];
        if (self.erase > 32) return std.fmt.bufPrint(scratch, "\x1b[{d}D\x1b[K", .{self.erase}) catch unreachable;
        for (0..self.erase) |i| @memcpy(scratch[i * 3 ..][0..3], "\x08 \x08");
        return scratch[0 .. self.erase * 3];
    }

    fn put(self: *Effect, c: u8) void {
        self.echo[self.length] = c;
        self.length += 1;
    }

    fn show(self: *Effect, modes: *const tty.Termios, c: u8) void {
        if (modes.lflag & tty.ECHO == 0) return;
        if (caret(modes, c)) {
            self.put('^');
            self.put(c ^ 0x40);
        } else self.put(c);
    }
};

fn caret(modes: *const tty.Termios, c: u8) bool {
    return modes.lflag & tty.ECHOCTL != 0 and ((c < 32 and c != '\t' and c != '\n') or c == 127);
}

/// One ring for completed lines and a mutable tail. Boundary bits never
/// collide with binary input. A single EOF mark can complete an empty read.
pub const Input = struct {
    slots: [capacity]u16 = undefined,
    head: usize = 0,
    count: usize = 0,
    committed: usize = 0,
    eof_count: usize = 0,
    literal: bool = false,

    /// A canonical overrun may discard editing bytes until a terminator.
    /// Fully committed input must be consumed before the master can write.
    pub fn writable(self: *const Input, modes: *const tty.Termios) bool {
        if (self.count == capacity) return false;
        return !modes.canonical() or self.count < capacity - 1 or self.committed == 0;
    }

    fn index(self: *const Input, offset: usize) usize {
        return (self.head + offset) % capacity;
    }

    fn at(self: *const Input, offset: usize) u16 {
        return self.slots[self.index(offset)];
    }

    fn push(self: *Input, value: u16, commit: bool) void {
        std.debug.assert(self.count < capacity);
        self.slots[self.index(self.count)] = value;
        self.count += 1;
        if (commit) self.committed = self.count;
        if (value == eof) self.eof_count += 1;
    }

    fn pop(self: *Input) u16 {
        const value = self.at(0);
        self.head = self.index(1);
        self.count -= 1;
        self.committed -= 1;
        if (value == eof) self.eof_count -= 1;
        return value;
    }

    /// Drop unfinished and readable input, including an escaped next byte.
    pub fn flush(self: *Input) void {
        self.head = 0;
        self.count = 0;
        self.committed = 0;
        self.eof_count = 0;
        self.literal = false;
    }

    /// Preserve bytes across a mode change but never expose internal marks.
    pub fn convert(self: *Input, canonical: bool) void {
        var keep: usize = 0;
        for (0..self.count) |i| {
            const value = self.at(i);
            if (value == eof) continue;
            self.slots[self.index(keep)] = value & 255;
            keep += 1;
        }
        self.count = keep;
        self.committed = keep;
        self.literal = false;
        self.eof_count = 0;
        // Already received raw bytes must be readable without another LF.
        if (canonical and keep != 0) self.slots[self.index(keep - 1)] |= end;
    }

    /// FIONREAD counts bytes, even though a zero-byte EOF also wakes readers.
    pub fn available(self: *const Input) usize {
        return self.committed - self.eof_count;
    }

    /// For a timed raw read, one byte suffices to start the interbyte timer.
    pub fn readable(self: *const Input, modes: *const tty.Termios) bool {
        if (modes.canonical() or modes.cc[tty.VTIME] != 0) return self.committed != 0;
        return self.committed >= @max(modes.cc[tty.VMIN], 1);
    }

    /// Copy at most one canonical line or all available raw input.
    pub fn take(self: *Input, dst: []u8) usize {
        var n: usize = 0;
        while (self.committed != 0 and n < dst.len) {
            const value = self.pop();
            if (value == eof) return n;
            dst[n] = @truncate(value);
            n += 1;
            if (value & end != 0) return n;
        }
        // An EOF immediately following a full read terminates that line,
        // not an extra empty line on the next read.
        if (n != 0 and self.committed != 0 and self.at(0) == eof) _ = self.pop();
        return n;
    }

    fn eraseLast(self: *Input, modes: *const tty.Termios) usize {
        self.count -= 1;
        var c: u8 = @truncate(self.at(self.count));
        if (modes.iflag & tty.IUTF8 != 0) {
            while (self.count > self.committed and c & 0xc0 == 0x80) {
                self.count -= 1;
                c = @truncate(self.at(self.count));
            }
        }
        return if (caret(modes, c)) 2 else 1;
    }

    fn erase(self: *Input, modes: *const tty.Termios, word: bool) usize {
        if (self.count == self.committed) return 0;
        if (!word) return self.eraseLast(modes);
        var spaces = true;
        var width: usize = 0;
        while (self.count != self.committed) {
            const c = self.at(self.count - 1);
            if (c != ' ' and c != '\t') {
                spaces = false;
            } else if (!spaces) break;
            width += self.eraseLast(modes);
        }
        return width;
    }

    fn translate(self: *const Input, modes: *const tty.Termios, input: u8) ?u8 {
        const c = if (modes.iflag & tty.ISTRIP != 0) input & 127 else input;
        if (self.literal) return c;
        if (c == '\r') {
            if (modes.iflag & tty.IGNCR != 0) return null;
            if (modes.iflag & tty.ICRNL != 0) return '\n';
        } else if (c == '\n' and modes.iflag & tty.INLCR != 0) return '\r';
        return c;
    }

    fn signalFor(modes: *const tty.Termios, c: u8) u32 {
        if (modes.lflag & tty.ISIG == 0) return 0;
        for ([_]usize{ tty.VINTR, tty.VQUIT, tty.VSUSP }, [_]u32{ abi.SIGINT, abi.SIGQUIT, abi.SIGTSTP }) |i, sig| {
            if (modes.matches(i, c)) return sig;
        }
        return 0;
    }

    /// An unquoted signal can discard both queues even at full capacity.
    /// Predict this before committing the byte, using the same input mapping.
    pub fn flushes(self: *const Input, modes: *const tty.Termios, input: u8) bool {
        if (self.literal or modes.lflag & tty.NOFLSH != 0) return false;
        return signalFor(modes, self.translate(modes, input) orelse return false) != 0;
    }

    /// Process one received byte. Reserve a slot for the end of a full
    /// line so a reader can always make progress after input overrun.
    pub fn feed(self: *Input, modes: *const tty.Termios, input: u8) Effect {
        var effect = Effect{};
        const c = self.translate(modes, input) orelse return effect;
        const literal = self.literal;
        self.literal = false;
        const canonical = modes.canonical();
        const extended = modes.lflag & tty.IEXTEN != 0;
        if (!literal) {
            effect.signal = signalFor(modes, c);
            if (effect.signal != 0) {
                if (modes.lflag & tty.NOFLSH == 0) self.flush();
                effect.show(modes, c);
                if (effect.length != 0) effect.put('\n');
                return effect;
            }
            if (canonical) {
                if (extended and modes.matches(tty.VLNEXT, c)) {
                    self.literal = true;
                    if (modes.lflag & tty.ECHO != 0) {
                        effect.put('^');
                        effect.put('\x08');
                    }
                    return effect;
                }
                const word = extended and modes.matches(tty.VWERASE, c);
                if (word or modes.matches(tty.VERASE, c) or (modes.cc[tty.VERASE] == 127 and c == 8)) {
                    const width = self.erase(modes, word);
                    if (width != 0 and modes.lflag & tty.ECHO != 0) {
                        if (modes.lflag & tty.ECHOE != 0) effect.erase = width else effect.show(modes, c);
                    }
                    return effect;
                }
                if (modes.matches(tty.VKILL, c)) {
                    self.count = self.committed;
                    effect.show(modes, c);
                    if (effect.length != 0 and modes.lflag & tty.ECHOK != 0) effect.put('\n');
                    return effect;
                }
                if (modes.matches(tty.VEOF, c)) {
                    if (self.count == capacity) return effect;
                    self.push(eof, true);
                    effect.wake = true;
                    return effect;
                }
            }
        }
        const finish = canonical and !literal and (c == '\n' or modes.matches(tty.VEOL, c) or
            (extended and modes.matches(tty.VEOL2, c)));
        if (self.count == capacity or (canonical and !finish and self.count == capacity - 1)) return effect;
        self.push(@as(u16, c) | if (finish) end else 0, finish or !canonical);
        effect.wake = finish or !canonical;
        effect.show(modes, c);
        if (finish and c == '\n' and effect.length == 0 and modes.lflag & tty.ECHONL != 0) effect.put(c);
        return effect;
    }
};

fn enter(q: *Input, modes: *const tty.Termios, bytes: []const u8) void {
    for (bytes) |byte| _ = q.feed(modes, byte);
}

test "line editing never touches completed records and erases UTF-8 atomically" {
    const t = std.testing;
    const modes = tty.Termios{};
    var input = Input{};
    var buf: [32]u8 = undefined;
    enter(&input, &modes, "a\r\x7fhi \xc3\xa9");
    try t.expectEqual(1, input.feed(&modes, 127).erase);
    enter(&input, &modes, "word \x17done\nbad\x15ok\n");
    try t.expectEqualStrings("a\n", buf[0..input.take(&buf)]);
    try t.expectEqualStrings("hi done\n", buf[0..input.take(&buf)]);
    try t.expectEqualStrings("ok\n", buf[0..input.take(&buf)]);
    try t.expect(!input.readable(&modes));
}

test "EOF records include empty reads and survive a partial destination" {
    const t = std.testing;
    const modes = tty.Termios{};
    var input = Input{};
    var buf: [6]u8 = undefined;
    enter(&input, &modes, "abc\x04\x04a\n\x04");
    try t.expectEqual(5, input.available());
    try t.expectEqualStrings("a", buf[0..input.take(buf[0..1])]);
    try t.expectEqualStrings("bc", buf[0..input.take(buf[0..2])]);
    try t.expectEqual(0, input.take(&buf));
    try t.expectEqualStrings("a\n", buf[0..input.take(&buf)]);
    try t.expect(input.readable(&modes) and input.available() == 0);
    try t.expectEqual(0, input.take(&buf));
    try t.expect(!input.readable(&modes));
}

test "special characters may be disabled, escaped, flushed or preserved" {
    const t = std.testing;
    var modes = tty.Termios{};
    var input = Input{};
    var buf: [16]u8 = undefined;
    enter(&input, &modes, "old\nstale");
    const intr = input.feed(&modes, 3);
    try t.expectEqual(abi.SIGINT, intr.signal);
    try t.expectEqualStrings("^C\n", intr.echo[0..intr.length]);
    try t.expectEqual(0, input.count);
    modes.lflag |= tty.NOFLSH;
    modes.cc[tty.VINTR] = 0;
    enter(&input, &modes, "\x16\x1a\x03\x00");
    try t.expectEqual(abi.SIGQUIT, input.feed(&modes, 28).signal);
    try t.expectEqual(abi.SIGTSTP, input.feed(&modes, 26).signal);
    _ = input.feed(&modes, '\n');
    try t.expectEqualStrings("\x1a\x03\x00\n", buf[0..input.take(&buf)]);
}

test "raw conversion, readiness thresholds, mode changes and input translation" {
    const t = std.testing;
    var modes = tty.Termios{};
    var input = Input{};
    var buf: [16]u8 = undefined;
    enter(&input, &modes, "a\x04b");
    modes.lflag = 0;
    modes.cc[tty.VMIN] = 3;
    input.convert(false);
    try t.expect(!input.readable(&modes));
    modes.cc[tty.VTIME] = 1;
    try t.expect(input.readable(&modes));
    modes.iflag = tty.IGNCR | tty.INLCR | tty.ISTRIP;
    enter(&input, &modes, "\r\n\x83\x04");
    input.convert(true);
    enter(&input, &.{}, "more");
    try t.expectEqualStrings("ab\r\x03\x04", buf[0..input.take(&buf)]);
    try t.expectEqual(0, input.available());
}

test "full input preserves a terminator slot and wraps without overwriting lines" {
    const t = std.testing;
    const modes = tty.Termios{};
    var input = Input{};
    var buf: [capacity]u8 = undefined;
    enter(&input, &modes, "ok\n");
    try t.expectEqual(3, input.take(&buf));
    for (0..capacity + 10) |_| _ = input.feed(&modes, 'x');
    try t.expect(!input.readable(&modes));
    try t.expect(input.feed(&modes, '\n').wake);
    try t.expect(!input.feed(&modes, 'z').wake);
    try t.expectEqual(capacity, input.take(&buf));
    try t.expectEqual(@as(u8, '\n'), buf[capacity - 1]);
    try t.expect(std.mem.allEqual(u8, buf[0 .. capacity - 1], 'x'));
}

/// Per-read timer for the four VMIN and VTIME combinations. A configuration
/// change invalidates the caller's previous threshold and deadline.
pub const ReadClock = struct {
    previous: usize = 0,
    deadline: u64 = forever,
    const forever = std.math.maxInt(u64);

    /// Return null to read now, including a zero-byte timeout. Otherwise
    /// return the earliest absolute microsecond deadline for the wait.
    pub fn until(self: *ReadClock, modes: *const tty.Termios, count: usize, wanted: usize, now: u64) ?u64 {
        if (modes.canonical()) return if (count != 0) null else forever;
        const minimum = @min(modes.cc[tty.VMIN], wanted);
        const interval = @as(u64, modes.cc[tty.VTIME]) * 100_000;
        if (minimum == 0) {
            if (count != 0 or interval == 0) return null;
            if (self.deadline == forever) self.deadline = now +| interval;
        } else {
            if (count >= minimum) return null;
            if (count == 0 or interval == 0) {
                self.deadline = forever;
            } else if (count != self.previous) self.deadline = now +| interval;
        }
        self.previous = count;
        return if (now >= self.deadline) null else self.deadline;
    }
};

test "raw reads distinguish polling, blocking, absolute and interbyte deadlines" {
    const t = std.testing;
    var modes = tty.Termios{ .lflag = 0 };
    var clock = ReadClock{};
    try t.expectEqual(std.math.maxInt(u64), clock.until(&modes, 0, 4, 90).?);
    modes.cc[tty.VMIN] = 0;
    try t.expect(clock.until(&modes, 0, 4, 90) == null);
    modes.cc[tty.VTIME] = 2;
    try t.expectEqual(200_100, clock.until(&modes, 0, 4, 100).?);
    try t.expectEqual(200_100, clock.until(&modes, 0, 4, 200).?);
    try t.expect(clock.until(&modes, 0, 4, 200_100) == null);
    clock = .{};
    modes.cc[tty.VMIN] = 3;
    try t.expectEqual(std.math.maxInt(u64), clock.until(&modes, 0, 4, 20).?);
    try t.expectEqual(200_100, clock.until(&modes, 1, 4, 100).?);
    try t.expectEqual(300_100, clock.until(&modes, 2, 4, 100_100).?);
    try t.expectEqual(300_100, clock.until(&modes, 2, 4, 200_100).?);
    try t.expect(clock.until(&modes, 2, 4, 300_100) == null);
    try t.expect(clock.until(&modes, 2, 2, 200_100) == null);
    try t.expect(clock.until(&modes, 3, 4, 200_100) == null);
}

test "a mapped control character bypasses saturation only when it flushes" {
    var modes = tty.Termios{};
    var input = Input{};
    modes.iflag |= tty.ISTRIP;
    try std.testing.expect(input.flushes(&modes, 0x83));
    modes.lflag |= tty.NOFLSH;
    try std.testing.expect(!input.flushes(&modes, 3));
    modes.lflag &= ~tty.NOFLSH;
    _ = input.feed(&modes, modes.cc[tty.VLNEXT]);
    try std.testing.expect(!input.flushes(&modes, 3));
    try std.testing.expectEqual(0, input.feed(&modes, 3).signal);
    modes.cc[tty.VINTR] = '\n';
    try std.testing.expect(input.flushes(&modes, '\r'));
    modes.iflag |= tty.IGNCR;
    try std.testing.expect(!input.flushes(&modes, '\r'));
}
