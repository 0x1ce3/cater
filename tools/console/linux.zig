//! Linux host console backend. One thread polls the UART and terminal.
//! Restore both sets of termios attributes on disconnect or I/O failure.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Port = @This();
const stdin = posix.STDIN_FILENO;

serial: linux.fd_t,
saved_serial: linux.termios,
saved_input: linux.termios,

fn raw(original: linux.termios) linux.termios {
    var attrs = original;
    attrs.iflag = .{};
    attrs.oflag = .{};
    attrs.lflag = .{};
    attrs.cc[@backingInt(linux.V.MIN)] = 1;
    attrs.cc[@backingInt(linux.V.TIME)] = 0;
    return attrs;
}

fn settings(original: linux.termios, baud: u32) !linux.termios {
    var name: [16]u8 = undefined;
    const tag = try std.fmt.bufPrint(&name, "B{d}", .{baud});
    const speed = std.meta.stringToEnum(linux.speed_t, tag) orelse return error.UnsupportedBaud;
    var attrs = raw(original);
    // The kernel TCSETS ABI encodes CBAUD in c_cflag, including high rates.
    const flags = linux.tc_cflag_t{ .CSIZE = .CS8, .CREAD = true, .CLOCAL = true };
    attrs.cflag = @bitCast(@as(u32, @bitCast(flags)) | @backingInt(speed));
    return attrs;
}

/// Open an existing tty without acquiring a new controlling terminal.
pub fn open(path: [:0]const u8, baud: u32) !Port {
    const saved_input = posix.tcgetattr(stdin) catch return error.InteractiveTerminalRequired;
    const result = linux.open(path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .NOENT => return error.PortNotFound,
        .ACCES, .PERM, .BUSY => return error.PortBusyOrAccessDenied,
        else => return error.OpenFailed,
    }
    const fd: linux.fd_t = @intCast(result);
    errdefer _ = linux.close(fd);
    if (linux.errno(linux.flock(fd, posix.LOCK.EX | posix.LOCK.NB)) != .SUCCESS) return error.PortBusyOrAccessDenied;
    const saved_serial = try posix.tcgetattr(fd);
    try posix.tcsetattr(fd, .NOW, try settings(saved_serial, baud));
    errdefer posix.tcsetattr(fd, .NOW, saved_serial) catch {};
    try posix.tcsetattr(stdin, .NOW, raw(saved_input));
    return .{ .serial = fd, .saved_serial = saved_serial, .saved_input = saved_input };
}

fn readReady(fd: linux.pollfd, buf: []u8) !usize {
    if (fd.revents & linux.POLL.IN != 0) {
        const n = posix.read(fd.fd, buf) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => return err,
        };
        if (n != 0) return n;
    }
    if (fd.revents != 0) return error.Disconnected;
    return 0;
}

/// Wake for either endpoint. Drain buffered output before reporting a hangup.
pub fn poll(self: *Port, rx: []u8, keys: []u8) !struct { usize, usize } {
    var fds = [_]linux.pollfd{
        .{ .fd = self.serial, .events = linux.POLL.IN },
        .{ .fd = stdin, .events = linux.POLL.IN },
    };
    _ = try posix.poll(&fds, -1);
    return .{ try readReady(fds[0], rx), try readReady(fds[1], keys) };
}

/// Bound the wait for space if an adapter stops accepting output.
pub fn writeAll(self: *Port, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = linux.write(self.serial, rest.ptr, rest.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.SerialWriteFailed;
                rest = rest[n..];
            },
            .INTR => continue,
            .AGAIN => {
                var fds = [_]linux.pollfd{.{ .fd = self.serial, .events = linux.POLL.OUT }};
                if (try posix.poll(&fds, 1000) == 0 or fds[0].revents & linux.POLL.OUT == 0)
                    return error.SerialWriteFailed;
            },
            else => return error.SerialWriteFailed,
        }
    }
}

/// Restore local echo before touching the potentially disconnected device.
pub fn close(self: *Port) void {
    posix.tcsetattr(stdin, .NOW, self.saved_input) catch {};
    posix.tcsetattr(self.serial, .NOW, self.saved_serial) catch {};
    _ = linux.close(self.serial);
}

test "serial settings use raw eight-bit input without parity or flow control" {
    const original = std.mem.zeroes(linux.termios);
    const attrs = try settings(original, 115200);
    try std.testing.expect(attrs.cflag.CSIZE == .CS8 and attrs.cflag.CREAD and attrs.cflag.CLOCAL);
    try std.testing.expect(!attrs.cflag.PARENB and !attrs.cflag.CSTOPB and !attrs.cflag.CRTSCTS);
    try std.testing.expect(!attrs.lflag.ECHO and !attrs.lflag.ICANON and !attrs.iflag.IXON);
    try std.testing.expectError(error.UnsupportedBaud, settings(original, 12345));
}
