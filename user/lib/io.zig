//! Zero-allocation formatted console I/O and interactive line reader for Cater userspace.

const std = @import("std");
const posix = @import("posix.zig");

/// Writes all bytes of `str` to file descriptor `fd`.
pub fn writeAll(fd: i32, str: []const u8) void {
    var written: usize = 0;
    while (written < str.len) {
        const rc = posix.write(fd, str[written..]);
        if (rc <= 0) {
            // Report short or failed redirected output without recursing on stderr.
            if (fd == 1) eprint("write failed ({d})\n", .{rc});
            break;
        }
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

/// Reads an interactive line from stdin (`fd 0`), echoing printable characters and supporting Backspace.
///
/// Returns the trimmed line slice without trailing `\r`/`\n`, or `null` on EOF.
pub fn readLine(buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var ch_buf: [1]u8 = undefined;

    while (true) {
        const n = posix.read(0, &ch_buf);
        if (n <= 0) {
            return if (len > 0) buf[0..len] else null;
        }
        const ch = ch_buf[0];

        if (ch == '\r' or ch == '\n') {
            writeAll(1, "\n");
            return buf[0..len];
        }
        if (ch == 0x7F or ch == 0x08) {
            if (len > 0) {
                len -= 1;
                writeAll(1, "\x08 \x08");
            }
            continue;
        }
        if (ch >= 0x20 and ch < 0x7F and len < buf.len) {
            buf[len] = ch;
            len += 1;
            writeAll(1, &.{ch});
        }
    }
}
