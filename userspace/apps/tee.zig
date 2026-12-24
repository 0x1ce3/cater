//! Userspace pipeline fan-out. The pipe fast path drains each duplicated
//! prefix exactly once. Other destinations still receive the stream when
//! one file fails. The process owns all opened descriptors until exit.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;
const io = cater.io;
const usage = "usage: tee [-ai] [--] [file ...]\n";
const limit = 32;

fn invalid() u8 {
    io.writeAll(2, usage);
    return 2;
}

const Output = struct {
    fd: i32,
    name: []const u8,

    fn fail(self: *Output, status: *u8) void {
        io.eprint("tee: {s}: write failed\n", .{self.name});
        _ = api.close(self.fd);
        self.fd = -1;
        status.* = 1;
    }

    fn write(self: *Output, status: *u8, data: []const u8) void {
        if (self.fd < 0) return;
        io.writeFully(self.fd, data) catch self.fail(status);
    }
};

fn read(fd: i32, buf: []u8) !usize {
    while (true) {
        const rc = api.read(fd, buf);
        if (rc == abi.negErrno(.EINTR)) continue;
        if (rc < 0) return error.ReadFailed;
        return @intCast(rc);
    }
}

// A positive tee result already delivered this prefix to standard output.
// Even an output error must drain the rest before duplicating more bytes.
fn drain(fd: i32, files: []Output, status: *u8, count: usize, append: bool, buf: []u8) !void {
    var left = count;
    if (!append and files.len == 1 and files[0].fd >= 0) {
        while (left != 0) {
            const n = api.splice(fd, null, files[0].fd, null, left, 0);
            if (n == abi.negErrno(.EINTR)) continue;
            if (n < 0) break;
            if (n == 0) return error.ReadFailed;
            left -= @intCast(n);
        }
    }
    while (left != 0) {
        const n = try read(fd, buf[0..left]);
        if (n == 0) return error.ReadFailed;
        for (files) |*out| out.write(status, buf[0..n]);
        left -= n;
    }
}

// Another process may share stdin. Only duplicate from a private pipe,
// so another reader cannot consume data between tee and the matching drain.
fn duplicate(outputs: []Output, status: *u8, buf: []u8) !bool {
    var stage: [2]i32 = undefined;
    if (api.pipe2(&stage, abi.O_CLOEXEC) != 0) return false;
    defer _ = api.close(stage[0]);
    defer _ = api.close(stage[1]);
    while (true) {
        const moved = api.splice(0, null, stage[1], null, buf.len, 0);
        if (moved == abi.negErrno(.EINTR)) continue;
        if (moved < 0) return false;
        if (moved == 0) return true;
        var left: usize = @intCast(moved);
        while (left > 0) {
            const n = api.tee(stage[0], 1, left, 0);
            if (n == abi.negErrno(.EINTR)) continue;
            if (n <= 0) {
                try drain(stage[0], outputs, status, left, true, buf);
                return false;
            }
            try drain(stage[0], outputs[1..], status, @intCast(n), false, buf);
            left -= @intCast(n);
        }
    }
}

fn relay(outputs: []Output, use_pipes: bool, status: *u8) !void {
    var buf: [abi.PIPE_BUF]u8 = undefined;
    if (use_pipes and try duplicate(outputs, status, &buf)) return;
    while (true) {
        const n = try read(0, &buf);
        if (n == 0) return;
        for (outputs) |*out| out.write(status, buf[0..n]);
    }
}

/// Copy standard input to standard output and each requested file.
pub fn main(args: []const [:0]const u8) u8 {
    var append = false;
    var ignore = false;
    var first: usize = 1;
    while (first < args.len) : (first += 1) {
        const arg = args[first];
        if (std.mem.eql(u8, arg, "--help")) {
            io.writeAll(1, usage ++ "Append with -a. Ignore SIGINT with -i. Write up to 32 files.\n");
            return 0;
        }
        if (std.mem.eql(u8, arg, "--")) {
            first += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        for (arg[1..]) |ch| switch (ch) {
            'a' => append = true,
            'i' => ignore = true,
            else => return invalid(),
        };
    }
    if (args.len - first > limit) return invalid();
    if (ignore and api.sigaction(abi.SIGINT, &.{ .handler = abi.SIG_IGN }, null) < 0) return 1;
    var outputs: [limit + 1]Output = undefined;
    outputs[0] = .{ .fd = 1, .name = "stdout" };
    var used: usize = 1;
    var status: u8 = 0;
    var input: abi.Stat = undefined;
    var output: abi.Stat = undefined;
    if (api.fstat(0, &input) < 0) {
        io.eprint("tee: cannot stat standard input\n", .{});
        return 1;
    }
    const valid = api.fstat(1, &output) == 0 and !io.feedsInput(&input, &output);
    if (!valid) {
        io.eprint("tee: invalid standard output\n", .{});
        outputs[0].fd = -1;
        status = 1;
    }
    const use_pipes = valid and input.st_mode & abi.S_IFMT == abi.S_IFIFO and
        output.st_mode & abi.S_IFMT == abi.S_IFIFO;
    const flags = abi.O_WRONLY | abi.O_CREAT | (if (append) abi.O_APPEND else @as(u32, 0));
    for (args[first..]) |path| {
        const fd = api.open(path.ptr, flags, 0o666);
        if (fd < 0) {
            io.eprint("tee: {s}: open failed ({d})\n", .{ path, fd });
            status = 1;
            continue;
        }
        // Compare the opened inode before truncating. A path lookup alone
        // would race rename and could destroy the source.
        if (api.fstat(@intCast(fd), &output) < 0 or io.feedsInput(&input, &output) or
            (!append and output.st_mode & abi.S_IFMT == abi.S_IFREG and api.ftruncate(@intCast(fd), 0) < 0))
        {
            io.eprint("tee: {s}: invalid output\n", .{path});
            _ = api.close(@intCast(fd));
            status = 1;
            continue;
        }
        outputs[used] = .{ .fd = @intCast(fd), .name = path };
        used += 1;
    }
    relay(outputs[0..used], use_pipes and !append and used == 2, &status) catch {
        io.eprint("tee: read failed\n", .{});
        status = 1;
    };
    for (outputs[1..used]) |out| {
        if (out.fd >= 0 and api.close(out.fd) < 0) status = 1;
    }
    return status;
}
