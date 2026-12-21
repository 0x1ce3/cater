//! Userspace terminal recording acceptance. Run each recorder in a child,
//! compare exact output including CRLF and reuse only private test files.
//! The scratch data volume carries one verified pair between test boots.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const capture = support.captureTool;

const record = "/bin/script";
const play = "/bin/scriptreplay";
const output = "/tmp/show";
const timing = "/tmp/timing";

fn remove(path: [*:0]const u8) void {
    assert(api.unlink(path, 0) == 0, "recording: cleanup");
}

fn put(path: [*:0]const u8, bytes: []const u8) void {
    const fd: i32 = @intCast(api.open(path, p.O_WRONLY | p.O_TRUNC | p.O_CREAT, 0o600));
    assert(fd >= 0 and api.write(fd, bytes) == bytes.len and api.close(fd) == 0, "recording: fixture");
}

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        capture(&.{ path, flag }, null, 0, expected, true);
    var info: [2]cater.abi.native.TerminalInfo = undefined;
    assert(cater.native.terminals(&info) == 1, "recording: both terminals released");
}

fn serial() void {
    const contents = "/tmp/tty.out";
    const clock = "/tmp/tty.tim";
    tool(&.{ play, "--check", clock, contents }, 0, "duration ");
    tool(&.{ play, "-m0", clock, contents }, 0, "[TTY] worker resumed");
    tool(&.{ "/bin/cat", contents }, 0, "/dev/pts/0");
    remove(contents);
    remove(clock);
}

fn commands() void {
    capture(&.{ record, "-qf", "-c", "echo hello" }, null, 0, "hello\r\n", true);
    capture(&.{ "/bin/cat", "/tmp/typescript" }, null, 0, "hello\r\n", true);
    remove("/tmp/typescript");
    capture(&.{ record, "-qe", "-t", timing, output, "--", "cat" }, "a\nb", 0, "a\r\nb", true);
    capture(&.{ record, "-qae", "-t", timing, output, "-c", "echo more; exit 17" }, "", 17, "more\r\n", true);
    capture(&.{ play, "-m", "0", timing, output }, null, 0, "a\r\nbmore\r\n", true);
    tool(&.{ play, "--check", timing, output }, 0, "bytes 10 duration ");
    capture(&.{ record, "-q", output, "-c", "exit 42" }, "", 0, "", true);
    capture(&.{ record, "-qe", output, "-c", "kill -TERM $$" }, null, 143, "", true);
    tool(&.{ record, "-qe", output, "--", "missing-tool" }, 127, "cannot run missing-tool");
    tool(&.{ record, "-c", "echo fail", "--", "ls" }, 2, "usage: script");
    remove(output);
    remove(timing);
}

fn interoperability() void {
    capture(&.{ "/bin/busybox", "script", "-qt" ++ timing, "-c", "echo busy", output }, null, 0, "busy\r\n", true);
    capture(&.{ play, timing, output, "100" }, null, 0, "busy\r\n", true);
    capture(&.{ record, "-qat", timing, output, "--", "echo", "cater" }, "", 0, "cater\r\n", true);
    capture(&.{ "/bin/busybox", "scriptreplay", timing, output, "100" }, null, 0, "busy\r\ncater\r\n", true);
    remove(output);
    remove(timing);
}

fn invalid() void {
    put(output, "safe");
    capture(&.{ record, "-qt", output, "/tmp/./show", "--", "echo" }, "", 125, "script: SameFile\n", true);
    tool(&.{ record, "-qt", "/dev/null", output }, 125, "RegularFileRequired");
    put(timing, "0.00 1\n1.0 4\n");
    capture(&.{ play, timing, output }, null, 1, "scriptreplay: SizeMismatch\n", true);
    capture(&.{ record, "-qat", timing, output, "--", "echo" }, "", 125, "script: SizeMismatch\n", true);
    capture(&.{ "/bin/cat", output }, null, 0, "safe", true);
    put(timing, "1 3\n");
    capture(&.{ play, timing, output }, null, 1, "scriptreplay: SizeMismatch\n", true);
    put(timing, "0 1\n0 3");
    capture(&.{ play, timing, output }, null, 1, "scriptreplay: TruncatedTiming\n", true);
    put(timing, "0 1\n0.5 xx\n");
    capture(&.{ play, timing, output }, null, 1, "scriptreplay: InvalidTiming\n", true);
    const long: [97]u8 = @splat('0');
    put(timing, &long);
    tool(&.{ play, "--check", timing, output }, 1, "LongTimingLine");
    put(timing, "0.25 1\n.5 3\n");
    capture(&.{ play, "--check", timing, output }, null, 0, "chunks 2 bytes 4 duration 0.750000s\n", true);
    capture(&.{ play, "-m0", timing, output }, null, 0, "safe", true);
    tool(&.{ play, timing, output, "0" }, 2, "usage: scriptreplay");
    capture(&.{ record, "-qt", timing, output, "--", "busybox", "true" }, "", 0, "", true);
    capture(&.{ play, "--check", timing, output }, null, 0, "chunks 0 bytes 0 duration 0.000000s\n", true);
    remove(output);
    remove(timing);
}

fn persistent(first: bool) void {
    const path = "/data/session.txt";
    const clock = "/data/session.tim";
    var st: p.Stat = undefined;
    if (first) {
        assert(api.fstatat(p.AT_FDCWD, path, &st, 0) == p.negErrno(.ENOENT), "recording: fresh disk");
        capture(&.{ record, "-qft", clock, path, "--", "echo", "first" }, "", 0, "first\r\n", true);
        capture(&.{ record, "-qt", path, "/data/SESSION.TXT" }, "", 125, "script: SameFile\n", true);
        capture(&.{ play, "-m0", clock, path }, null, 0, "first\r\n", true);
        return;
    }
    capture(&.{ play, "-m0", clock, path }, null, 0, "first\r\n", true);
    capture(&.{ record, "-qaft", clock, path, "--", "echo", "second" }, "", 0, "second\r\n", true);
    capture(&.{ play, "-m0", clock, path }, null, 0, "first\r\nsecond\r\n", true);
    remove(path);
    remove(clock);
}

/// Check serial shell input, both musl builds, BusyBox and FAT32 persistence.
pub fn run(first: bool) void {
    serial();
    cater.io.writeAll(1, passed(126) ++ "Recorded shell, nested foreground jobs, resume and terminal restore\n");
    commands();
    cater.io.writeAll(1, passed(127) ++ "Session recording, piped EOF, status propagation, append and replay\n");
    interoperability();
    cater.io.writeAll(1, passed(128) ++ "BusyBox timing exchange, recording and playback in both directions\n");
    invalid();
    cater.io.writeAll(1, passed(129) ++ "Recording validation, file aliases, truncated records and empty sessions\n");
    probe("--recording", "musl recording, resize and resume passed\n");
    cater.io.writeAll(1, passed(130) ++ "Recorder resize, echo suppression, job stops and continuation\n");
    probe("--record-io", "musl binary recording and playback passed\n");
    cater.io.writeAll(1, passed(131) ++ "Binary playback, full-duplex backpressure and final output drain\n");
    probe("--record-shutdown", "musl recorder shutdown and write rollback passed\n");
    cater.io.writeAll(1, passed(132) ++ "Recorder shutdown, signal escalation and partial write rollback\n");
    persistent(first);
    cater.io.writeAll(1, passed(133) ++ "Persistent recordings, FAT32 playback, alias checks and append across boots\n");
}
