//! Zero-allocation formatted console I/O and interactive line reader for Cater userspace.

const std = @import("std");
const posix = @import("posix.zig");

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
        if (rc <= 0) return error.WriteFailed;
        written += @intCast(rc);
    }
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

/// Reads a serial line with UTF-8 backspace handling. An oversized line is
/// discarded in full so a truncated path cannot become a redirection target.
/// Returns null on EOF and an empty slice for a rejected line.
pub fn readLine(buf: []u8) ?[]const u8 {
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
            writeAll(1, "\n");
            break;
        }
        if (overflow) continue;
        if (ch == 0x7F or ch == 0x08) {
            if (len > 0) {
                len -= 1;
                while (len > 0 and buf[len] & 0xc0 == 0x80) len -= 1;
                writeAll(1, "\x08 \x08");
            }
        } else if (ch >= 0x20 or ch == '\t') {
            if (len == buf.len) {
                overflow = true;
                continue;
            }
            buf[len] = ch;
            len += 1;
            writeAll(1, &.{ch});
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
