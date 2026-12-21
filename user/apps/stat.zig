//! Userspace file metadata. Each row comes from one statx snapshot. The
//! command uses bounded local output and never opens a device for reading.

const std = @import("std");
const cater = @import("cater");
const p = cater.abi.posix;
const api = cater.posix;
const utc = cater.datetime;
const Writer = std.Io.Writer;
const eql = std.mem.eql;
const usage =
    "usage: stat [-L] [-c FORMAT] [--] FILE...\n" ++
    "  %n name, %i inode, %f mode, %a permissions, %h links, %s bytes, %b blocks\n" ++
    "  %x access, %y modification, %z change, %w birth. Uppercase prints Unix seconds.\n";
const standard =
    "  File: %n\n" ++
    "  Size: %s  Blocks: %b  Inode: %i  Links: %h  Mode: %a\n" ++
    "Access: %x\nModify: %y\nChange: %z\n Birth: %w";

fn timestamp(w: *Writer, field: u8, sx: *const p.Statx) !void {
    const upper = std.ascii.isUpper(field);
    const ts = switch (std.ascii.toLower(field)) {
        'x' => sx.stx_atime,
        'y' => sx.stx_mtime,
        'z' => sx.stx_ctime,
        'w' => if (sx.stx_mask & p.STATX_BTIME != 0) sx.stx_btime else return w.writeAll(if (upper) "0" else "-"),
        else => unreachable,
    };
    if (!upper and cater.abi.calendar.Date.fromUnix(ts.tv_sec) != null)
        return utc.render(w, utc.fromStatx(ts), "%F %T.%N %z");
    if (!upper) try w.writeByte('@');
    if (ts.tv_sec < 0) try w.writeByte('-');
    try w.print("{d}", .{@abs(ts.tv_sec)});
}

fn render(w: *Writer, name: []const u8, sx: *const p.Statx, format: []const u8) !void {
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] != '%') {
            try w.writeByte(format[i]);
            continue;
        }
        i += 1;
        if (i == format.len) return error.InvalidFormat;
        switch (format[i]) {
            'n' => try w.writeAll(name),
            'i' => try w.print("{d}", .{sx.stx_ino}),
            'a' => try w.print("{o}", .{sx.stx_mode & 0o7777}),
            'f' => try w.print("{x}", .{sx.stx_mode}),
            's' => try w.print("{d}", .{sx.stx_size}),
            'b' => try w.print("{d}", .{sx.stx_blocks}),
            'h' => try w.print("{d}", .{sx.stx_nlink}),
            'w', 'W', 'x', 'X', 'y', 'Y', 'z', 'Z' => try timestamp(w, format[i], sx),
            '%' => try w.writeByte('%'),
            else => return error.InvalidFormat,
        }
    }
    try w.writeByte('\n');
}

fn show(path: [:0]const u8, flags: u32, format: []const u8) !bool {
    var sx: p.Statx = undefined;
    const rc = api.statx(p.AT_FDCWD, path.ptr, flags, p.STATX_BASIC_STATS | p.STATX_BTIME, &sx);
    if (rc < 0) {
        cater.io.eprint("stat: {s} ({d})\n", .{ path, rc });
        return false;
    }
    var buf: [2048]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try render(&w, path, &sx, format);
    try cater.io.writeFully(1, w.buffered());
    return true;
}

fn help(code: u8) u8 {
    cater.io.writeAll(if (code == 0) 1 else 2, usage);
    return code;
}

/// Follow the final link only with -L. Report missing birth times explicitly.
pub fn main(args: []const [:0]const u8) u8 {
    var rest = args[1..];
    var flags: u32 = p.AT_SYMLINK_NOFOLLOW;
    var format: []const u8 = standard;
    while (rest.len > 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const arg = rest[0];
        rest = rest[1..];
        if (eql(u8, arg, "--")) break;
        if (eql(u8, arg, "--help")) return help(0);
        if (eql(u8, arg, "-L")) {
            flags = 0;
        } else if (eql(u8, arg, "-c") and rest.len != 0) {
            format = rest[0];
            rest = rest[1..];
        } else return help(2);
    }
    if (rest.len == 0) return help(2);
    var status: u8 = 0;
    for (rest) |path| {
        const ok = show(path, flags, format) catch |err| {
            cater.io.eprint("stat: {s}\n", .{@errorName(err)});
            return if (err == error.InvalidFormat) 2 else 1;
        };
        if (!ok) status = 1;
    }
    return status;
}
