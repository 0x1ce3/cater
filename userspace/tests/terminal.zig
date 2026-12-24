//! Userspace console acceptance. Only PID 1 orchestrates the terminal and
//! its foreground child. The host supplies bytes after explicit markers.

const harness = @import("command.zig");
const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const io = cater.io;
const p = cater.abi.posix;
const tty = p.tty;
const support = @import("support.zig");
const assert = support.assert;
const passed = support.passed;

fn modes() tty.Termios {
    var result: tty.Termios = undefined;
    assert(api.tcgetattr(0, &result) == 0, "terminal: get modes");
    return result;
}

fn expectInput(expected: []const u8) void {
    var buf: [32]u8 = undefined;
    const n = api.read(0, &buf);
    assert(n == expected.len and std.mem.eql(u8, expected, buf[0..expected.len]), "terminal: serial bytes");
}

fn readable(count: i32) void {
    var fds = [_]p.PollFd{.{ .fd = 0, .events = p.POLLIN }};
    const n = api.poll(&fds, if (count == 0) 0 else 5000);
    assert(n == @as(i64, @intFromBool(count != 0)), "terminal: readiness");
    var available: i32 = -1;
    assert(api.ioctl(0, tty.FIONREAD, @intFromPtr(&available)) == 0 and available == count, "terminal: FIONREAD");
}

fn serial(original: tty.Termios) void {
    io.writeAll(1, "[TTY] line ready\n");
    readable(3);
    expectInput("ab\n");
    io.writeAll(1, "[TTY] eof ready\n");
    expectInput("");
    var raw = original;
    raw.lflag &= ~(tty.ICANON | tty.ECHO | tty.ISIG);
    raw.iflag = 0;
    raw.cc[tty.VMIN] = 3;
    raw.cc[tty.VTIME] = 0;
    assert(api.tcsetattr(0, tty.TCSETSF, &raw) == 0, "terminal: raw mode");
    io.writeAll(1, "[TTY] binary ready\n");
    readable(3);
    expectInput("\x03\x00\x7f");
    raw.cc[tty.VTIME] = 1;
    assert(api.tcsetattr(0, tty.TCSETS, &raw) == 0, "terminal: interbyte mode");
    io.writeAll(1, "[TTY] interbyte ready\n");
    expectInput("z");
    io.writeAll(1, "[TTY] flush ready\n");
    readable(1);
    assert(api.tcsetattr(0, tty.TCSETSF, &original) == 0, "terminal: flush and restore");
    readable(0);
}

/// The left side of a real pipeline. Its foreground restore must include
/// the job's private echo setting, even after a background read stopped it.
pub fn worker() u8 {
    const group = api.getpgid(0);
    var silent: tty.Termios = undefined;
    if (group <= 1 or api.tcgetpgrp(0) != group or api.tcgetattr(0, &silent) != 0) return 1;
    silent.lflag &= ~tty.ECHO;
    if (api.tcsetattr(0, tty.TCSETS, &silent) != 0) return 2;
    io.writeAll(1, "[TTY] worker ready\n");
    var buf: [32]u8 = undefined;
    const n = api.read(0, &buf);
    if (n != 5 or !std.mem.eql(u8, buf[0..5], "okay\n")) return 3;
    var current: tty.Termios = undefined;
    if (api.tcgetattr(0, &current) != 0 or !std.meta.eql(silent, current) or api.tcgetpgrp(0) != group) return 4;
    io.writeAll(1, "[TTY] worker resumed\n");
    _ = api.read(0, &buf);
    return 5;
}

fn shell() void {
    io.writeAll(1, "[TTY] start shell\n");
    const pid = api.fork();
    assert(pid >= 0, "terminal: fork shell");
    if (pid == 0) {
        if (api.chdir("/") != 0) api.exitGroup(126);
        const argv = [_:null]?[*:0]const u8{"/bin/sh"};
        const env = [_:null]?[*:0]const u8{ "PATH=/bin", "TERM=ansi" };
        _ = api.execve("/bin/sh", &argv, &env);
        api.exitGroup(127);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, p.WUNTRACED) == pid and status == 0, "terminal: shell exit");
    assert(api.tcgetpgrp(0) == api.getpgid(0), "terminal: parent handoff");
    assert(api.wait4(-1, null, p.WNOHANG) == p.negErrno(.ECHILD), "terminal: no job left behind");
}

/// Check the ABI, real UART input and terminal transitions on each boot.
pub fn run() void {
    const original = modes();
    assert(original.canonical() and original.lflag & tty.ECHO != 0, "terminal: defaults");
    assert(api.tcgetsid(0) == api.getsid(0) and api.tcgetpgrp(0) == api.getpgid(0), "terminal: initial ownership");
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, "--terminal" }, null, 0, "musl terminal passed\n", true);
    for ([_][*:0]const u8{ "/bin/busybox", "/usr/bin/busybox" }) |path| {
        harness.captureTool(&.{ path, "tty" }, null, 0, "/dev/console\n", true);
        harness.tool(&.{ path, "stty", "size" }, 0, "24 80");
    }
    io.writeAll(1, passed(76) ++ "Terminal modes, device names, resize signals and noncanonical timeouts\n");
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        harness.captureTool(&.{ path, "--terminal-jobs" }, null, 0, "musl terminal jobs passed\n", true);
    assert(std.meta.eql(original, modes()), "terminal: Linux restore");
    io.writeAll(1, passed(77) ++ "Terminal groups, detached sessions, stopped reads, writes and mode changes\n");
    serial(original);
    io.writeAll(1, passed(78) ++ "Serial input, editing, EOF, binary bytes, interbyte deadline and flush\n");
    shell();
    io.writeAll(1, "\n");
    assert(std.meta.eql(original, modes()), "terminal: shell restore");
    io.writeAll(1, passed(79) ++ "Shell jobs, pipeline stop, background read, foreground restore and interrupts\n");
}
