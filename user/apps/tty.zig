//! Userspace terminal identification and diagnostics. Inventory mode
//! copies one bounded snapshot and never opens or changes a terminal.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const abi = cater.abi.native;
const p = cater.abi.posix;
const eql = std.mem.eql;

const usage = "usage: tty [-s|-v|-a]\n" ++
    "Print the terminal on stdin, test silently (-s), show its modes (-v), or list all terminals (-a).\n";

fn inventory() u8 {
    var rows: [abi.terminal_capacity]abi.TerminalInfo = undefined;
    const n = cater.native.terminals(&rows);
    if (n < 0) {
        io.eprint("tty: snapshot failed ({d})\n", .{n});
        return 1;
    }
    io.writeAll(1, "DEVICE          SID    FG ROWS COLS OPEN   IN  OUT MODE\n");
    for (rows[0..@intCast(n)]) |row| {
        var buf: [32]u8 = undefined;
        const path = if (row.index < 0)
            "/dev/console"
        else
            std.fmt.bufPrint(&buf, "/dev/pts/{d}", .{row.index}) catch unreachable;
        io.print("{s:<13} {d:>5} {d:>5} {d:>4} {d:>4} {d:>4} {d:>4} {d:>4} {s}", .{
            path,            row.session,      row.foreground,                             row.rows, row.cols, row.slave_opens,
            row.input_bytes, row.output_bytes, if (row.canonical != 0) "canon" else "raw",
        });
        if (row.echo != 0) io.writeAll(1, " echo");
        if (row.locked != 0) io.writeAll(1, " locked");
        if (row.exclusive != 0) io.writeAll(1, " exclusive");
        if (row.packet != 0) io.writeAll(1, " packet");
        if (row.stopped != 0) io.writeAll(1, " stopped");
        if (row.hung_up != 0) io.writeAll(1, " hung-up");
        io.writeAll(1, "\n");
    }
    return 0;
}

/// Report a terminal name on success and distinguish a non-tty from bad arguments.
pub fn main(args: []const [:0]const u8) u8 {
    const option: []const u8 = if (args.len > 1) args[1] else "";
    const silent = eql(u8, option, "-s");
    const verbose = eql(u8, option, "-v");
    if (args.len == 2 and eql(u8, option, "-a")) return inventory();
    if (args.len == 2 and eql(u8, option, "--help")) {
        io.writeAll(1, usage);
        return 0;
    }
    if (args.len > 2 or (args.len == 2 and !silent and !verbose)) {
        io.writeAll(2, usage);
        return 2;
    }
    var modes: p.tty.Termios = undefined;
    if (api.tcgetattr(0, &modes) != 0) {
        if (!silent) io.writeAll(1, "not a tty\n");
        return 1;
    }
    if (silent) return 0;
    var buf: [128]u8 = undefined;
    const n = api.readlinkat(p.AT_FDCWD, "/proc/self/fd/0", &buf);
    if (n <= 0 or n >= buf.len) {
        io.writeAll(2, "tty: terminal name unavailable\n");
        return 1;
    }
    io.print("{s}\n", .{buf[0..@intCast(n)]});
    if (verbose) {
        var size: p.Winsize = undefined;
        if (api.windowSize(0, &size) < 0) return 1;
        io.print("rows {d} columns {d} {s} {s}\n", .{
            size.rows,                                               size.cols, if (modes.canonical()) "canonical" else "raw",
            if (modes.lflag & p.tty.ECHO != 0) "echo" else "noecho",
        });
        const sid = api.tcgetsid(0);
        const fg = api.tcgetpgrp(0);
        if (sid > 0 and fg >= 0)
            io.print("session {d} foreground {d}\n", .{ sid, fg })
        else
            io.writeAll(1, "no controlling session\n");
    }
    return 0;
}
