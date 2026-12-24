//! Userspace Unix98 pseudoterminal SDK. Each pair owns two close-on-exec
//! descriptors. Start a new session from a single-threaded launcher. The
//! parent waits for complete standard-stream setup before returning.

const std = @import("std");
const api = @import("posix.zig");
const p = @import("cater_abi").posix;
const tty = p.tty;
const flags = p.O_RDWR | p.O_CLOEXEC | p.O_NOCTTY;

/// Independent master and slave descriptions.
pub const Pair = struct {
    master: i32 = -1,
    slave: i32 = -1,

    /// Close the remaining members of an owned pair.
    pub fn close(self: *Pair) void {
        if (self.slave >= 0) _ = api.close(self.slave);
        if (self.master >= 0) _ = api.close(self.master);
        self.* = .{};
    }
};

/// Set the open lock without disturbing existing slave descriptors.
pub fn setLocked(master: i32, locked: bool) i64 {
    const value: i32 = @intFromBool(locked);
    return api.ioctl(master, tty.TIOCSPTLCK, @intFromPtr(&value));
}

/// Return the slave index or a negative Linux errno.
pub fn number(master: i32) i64 {
    var index: u32 = 0;
    const rc = api.ioctl(master, tty.TIOCGPTN, @intFromPtr(&index));
    return if (rc < 0) rc else index;
}

/// Write a terminated slave path and return its length without the terminator.
pub fn name(master: i32, buffer: []u8) i64 {
    const index = number(master);
    if (index < 0) return index;
    const path = std.fmt.bufPrintSentinel(buffer, "/dev/pts/{d}", .{index}, 0) catch return p.negErrno(.ERANGE);
    return @intCast(path.len);
}

/// Resize either endpoint, notifying the foreground group when changed.
pub fn resize(fd: i32, size: *const p.Winsize) i64 {
    return api.ioctl(fd, tty.TIOCSWINSZ, @intFromPtr(size));
}

/// Open and configure a pair. A failed step leaves the caller's output intact.
pub fn open(result: *Pair, modes: ?*const tty.Termios, size: ?*const p.Winsize) i64 {
    const master = api.open("/dev/ptmx", flags, 0);
    if (master < 0) return master;
    var pair = Pair{ .master = @intCast(master) };
    defer pair.close();
    const unlock = setLocked(pair.master, false);
    if (unlock < 0) return unlock;
    const slave = api.ioctl(pair.master, tty.TIOCGPTPEER, flags);
    if (slave < 0) return slave;
    pair.slave = @intCast(slave);
    if (modes) |value| {
        const rc = api.tcsetattr(pair.slave, tty.TCSETS, value);
        if (rc < 0) return rc;
    }
    if (size) |value| {
        const rc = resize(pair.slave, value);
        if (rc < 0) return rc;
    }
    result.* = pair;
    pair = .{};
    return 0;
}

/// Establish a new controlling session in a child. The caller must exit
/// on error because some standard descriptors may already have changed.
pub fn login(slave: i32) i64 {
    const session = api.setsid();
    if (session < 0) return session;
    const control = api.ioctl(slave, tty.TIOCSCTTY, 0);
    if (control < 0) return control;
    for (0..3) |i| {
        const fd: i32 = @intCast(i);
        const rc = if (fd == slave) api.fcntl(fd, p.F_SETFD, 0) else api.dup3(slave, fd, 0);
        if (rc < 0) return rc;
    }
    if (slave > 2) _ = api.close(slave);
    return 0;
}

fn handoff(writer: i32, slave: i32) i64 {
    const rc = login(slave);
    const bytes = std.mem.asBytes(&rc);
    while (true) {
        const n = api.write(writer, bytes);
        if (n == p.negErrno(.EINTR)) continue;
        _ = api.close(writer);
        if (n != bytes.len or rc != 0) api.exitGroup(126);
        return 0;
    }
}

/// Fork with a controlling terminal. The parent receives a master and
/// child PID. The child sees zero with its terminal installed on 0, 1, 2.
pub fn fork(master: *i32, modes: ?*const tty.Termios, size: ?*const p.Winsize) i64 {
    var pair: Pair = .{};
    const status = open(&pair, modes, size);
    if (status < 0) return status;
    var ack: [2]i32 = undefined;
    const rc = api.pipe2(&ack, p.O_CLOEXEC);
    if (rc != 0) {
        pair.close();
        return rc;
    }
    // The writer is the fourth open descriptor, even with no inherited
    // standard streams. Child redirection cannot overwrite it.
    const pid = api.fork();
    if (pid == 0) {
        _ = api.close(ack[0]);
        _ = api.close(pair.master);
        return handoff(ack[1], pair.slave);
    }
    _ = api.close(ack[1]);
    defer _ = api.close(ack[0]);
    _ = api.close(pair.slave);
    if (pid < 0) {
        _ = api.close(pair.master);
        return pid;
    }

    var result: i64 = undefined;
    while (true) {
        const n = api.read(ack[0], std.mem.asBytes(&result));
        if (n == p.negErrno(.EINTR)) continue;
        if (n != @sizeOf(i64)) {
            result = if (n < 0) n else p.negErrno(.EIO);
            _ = api.kill(@intCast(pid), p.SIGKILL);
        }
        break;
    }
    if (result != 0) {
        _ = api.close(pair.master);
        while (api.wait4(@intCast(pid), null, 0) == p.negErrno(.EINTR)) {}
        return result;
    }
    master.* = pair.master;
    return pid;
}
