//! Zero-allocation formatted console I/O and interactive line reader for Cater userspace.

const std = @import("std");
const posix = @import("posix.zig");
const abi = @import("cater_abi").posix;

/// Reject feedback into the same file or pipe. Terminal and socket
/// directions can legitimately share their device or endpoint identity.
pub fn feedsInput(input: *const abi.Stat, output: *const abi.Stat) bool {
    const kind = input.st_mode & abi.S_IFMT;
    return (kind == abi.S_IFREG or kind == abi.S_IFIFO) and
        kind == output.st_mode & abi.S_IFMT and input.st_dev == output.st_dev and input.st_ino == output.st_ino;
}

/// Writes all bytes of `str` to file descriptor `fd`.
pub fn writeAll(fd: i32, str: []const u8) void {
    writeFully(fd, str) catch {
        if (fd == 1) eprint("write failed\n", .{});
    };
}

/// Finish a possibly short transfer, propagating errors to file tools.
pub fn writeFully(fd: i32, str: []const u8) error{WriteFailed}!void {
    var written: usize = 0;
    while (written < str.len) {
        const rc = posix.write(fd, str[written..]);
        if (rc == abi.negErrno(.EINTR)) continue;
        if (rc <= 0) return error.WriteFailed;
        written += @intCast(rc);
    }
}

/// Write a path component without emitting control sequences or embedded
/// newlines. Escape backslashes so each escaped byte is unambiguous.
pub fn writeEscaped(fd: i32, text: []const u8) !void {
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c >= ' ' and c <= '~' and c != '\\') continue;
        try writeFully(fd, text[start..i]);
        const hex = "0123456789abcdef";
        try writeFully(fd, &.{ '\\', 'x', hex[c >> 4], hex[c & 15] });
        start = i + 1;
    }
    try writeFully(fd, text[start..]);
}

/// Formats and writes to stdout (`fd 1`) using a fixed 512-byte stack buffer.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    writeAll(1, w.buffered());
}

/// Formats and writes to stderr (`fd 2`) using a fixed 512-byte stack buffer.
pub fn eprint(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    writeAll(2, w.buffered());
}

// A terminal read can be a full line, a partial line terminated by EOF,
// or an empty EOF. Read the whole kernel record before enforcing the
// smaller command limit so no suffix can execute as a second command.
fn canonicalLine(buf: []u8) ?[]const u8 {
    var record: [4096]u8 = undefined;
    const n = posix.read(0, &record);
    if (n == abi.negErrno(.EINTR)) return buf[0..0];
    if (n <= 0) return null;
    const line = std.mem.trimEnd(u8, record[0..@intCast(n)], "\n\r");
    if (line.len > buf.len) {
        eprint("line too long (limit {d} bytes)\n", .{buf.len});
        return buf[0..0];
    }
    if (!std.unicode.utf8ValidateSlice(line) or std.mem.indexOfScalar(u8, line, 0) != null) {
        eprint("invalid command input\n", .{});
        return buf[0..0];
    }
    @memcpy(buf[0..line.len], line);
    return buf[0..line.len];
}

/// Read a canonical terminal line or edit a byte stream locally. An oversized line is
/// discarded in full so a truncated path cannot become a redirection target.
/// Returns null on EOF and an empty slice for a rejected line.
pub fn readLine(buf: []u8) ?[]const u8 {
    var modes: abi.tty.Termios = undefined;
    const terminal = posix.tcgetattr(0, &modes) == 0;
    if (terminal and modes.canonical()) return canonicalLine(buf);
    const echo = terminal and modes.lflag & abi.tty.ECHO == 0;
    var len: usize = 0;
    var overflow = false;
    var ch_buf: [1]u8 = undefined;

    while (true) {
        const n = posix.read(0, &ch_buf);
        if (n <= 0) {
            if (len == 0) return null;
            break;
        }
        const ch = ch_buf[0];
        if (ch == '\r' or ch == '\n') {
            if (echo) writeAll(1, "\n");
            break;
        }
        if (overflow) continue;
        if (ch == 0x7F or ch == 0x08) {
            if (len > 0) {
                len -= 1;
                while (len > 0 and buf[len] & 0xc0 == 0x80) len -= 1;
                if (echo) writeAll(1, "\x08 \x08");
            }
        } else if (ch >= 0x20 or ch == '\t') {
            if (len == buf.len) {
                overflow = true;
                continue;
            }
            buf[len] = ch;
            len += 1;
            if (echo) writeAll(1, &.{ch});
        }
    }
    if (overflow) {
        eprint("line too long (limit {d} bytes)\n", .{buf.len});
        return buf[0..0];
    }
    if (!std.unicode.utf8ValidateSlice(buf[0..len])) {
        eprint("invalid UTF-8 input\n", .{});
        return buf[0..0];
    }
    return buf[0..len];
}
