//! Userspace PTY relay. One parent owns the master, both short-transfer
//! buffers and the direct child. Consume blocked signals in the same poll
//! loop as terminal I/O. Restore the outer terminal before stopping.

const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const tty = p.tty;
const transcript = @import("transcript.zig");

/// Terminal settings sampled before fork. Never make a pipe echo its input.
pub const Outer = struct {
    modes: tty.Termios = .{},
    size: p.Winsize = .{ .rows = 24, .cols = 80 },
    terminal: bool = false,
    raw: bool = false,

    /// Verify that recorder descriptors cannot take a standard stream slot.
    pub fn init() !Outer {
        for (0..3) |fd| if (api.fcntl(@intCast(fd), p.F_GETFD, 0) < 0) return error.StandardStreams;
        var outer = Outer{};
        const rc = api.tcgetattr(0, &outer.modes);
        if (rc == p.negErrno(.ENOTTY)) {
            outer.modes.lflag &= ~(tty.ECHO | tty.ECHONL);
            _ = api.windowSize(1, &outer.size);
            return outer;
        }
        if (rc != 0 or api.windowSize(0, &outer.size) != 0) return error.Terminal;
        outer.terminal = true;
        try outer.foreground();
        return outer;
    }

    fn foreground(self: *const Outer) !void {
        if (!self.terminal) return;
        const fg = api.tcgetpgrp(0);
        if (fg > 0 and fg != api.getpgid(0)) return error.Background;
    }

    fn activate(self: *Outer) !void {
        if (!self.terminal) return;
        try self.foreground();
        var raw = self.modes;
        raw.iflag = 0;
        raw.oflag = 0;
        raw.lflag = 0;
        raw.cc[tty.VMIN] = 1;
        raw.cc[tty.VTIME] = 0;
        if (api.tcsetattr(0, tty.TCSETS, &raw) != 0) return error.RawMode;
        self.raw = true;
    }

    fn restore(self: *Outer) !void {
        if (!self.raw) return;
        if (api.tcsetattr(0, tty.TCSETS, &self.modes) != 0) return error.RestoreTerminal;
        self.raw = false;
    }

    fn resize(self: *Outer, master: i32) !void {
        if (api.windowSize(if (self.terminal) 0 else 1, &self.size) < 0) {
            if (self.terminal) return error.WindowSize;
            return;
        }
        if (cater.pty.resize(master, &self.size) != 0) return error.Resize;
    }
};

/// Signals handled synchronously by the recorder. The child restores its
/// inherited mask before exec. The recorder never unblocks a failed write.
pub const mask = blk: {
    var bits: u64 = 0;
    for ([_]u32{ p.SIGCHLD, p.SIGWINCH, p.SIGHUP, p.SIGINT, p.SIGTERM, p.SIGQUIT, p.SIGTSTP, p.SIGPIPE, p.SIGXFSZ }) |sig|
        bits |= p.signalBit(sig);
    break :blk bits;
};

const Buffer = struct {
    storage: [1024]u8 = undefined,
    offset: usize = 0,
    length: usize = 0,

    fn pending(self: *const Buffer) []const u8 {
        return self.storage[self.offset..self.length];
    }

    fn fill(self: *Buffer, count: usize) void {
        self.offset = 0;
        self.length = count;
    }

    fn send(self: *Buffer, fd: i32) !void {
        const bytes = self.pending();
        var size = bytes.len;
        while (size != 0) {
            const n = api.write(fd, bytes[0..size]);
            if (n == p.negErrno(.EINTR)) return;
            if (n == p.negErrno(.EAGAIN)) {
                // A writable pipe can still reject an atomic block larger
                // than its current free space. Try a smaller prefix.
                if (fd != 1) return;
                size /= 2;
                continue;
            }
            if (fd != 1 and n == p.negErrno(.EIO)) {
                // The slave may close between POLLOUT and this write.
                self.fill(0);
                return;
            }
            if (n <= 0) return error.Write;
            self.offset += @intCast(n);
            return;
        }
    }

    fn display(self: *Buffer) !void {
        // A pipeline consumer can stall. Keep signal delivery live without
        // leaving the shell's shared open description nonblocking.
        const flags = api.fcntl(1, p.F_GETFL, 0);
        if (flags < 0) return error.OutputFlags;
        const changed = flags & p.O_NONBLOCK == 0 and api.fcntl(1, p.F_SETFL, p.O_NONBLOCK) == 0;
        defer if (changed) {
            _ = api.fcntl(1, p.F_SETFL, 0);
        };
        try self.send(1);
    }
};

/// Supervise one isolated session. No background worker retains the master.
pub const Relay = struct {
    pid: u32,
    master: i32,
    signals: i32,
    outer: Outer,
    files: *transcript.Transcript,
    flush: bool,
    input: Buffer = .{},
    output: Buffer = .{},
    input_done: bool = false,
    disconnected: bool = false,
    status: ?u8 = null,
    tail: usize = 0,
    deadline: ?u64 = null,

    fn signal(self: *Relay, sig: u32, whole: bool) void {
        if (self.status != null) return;
        const fg = api.tcgetpgrp(self.master);
        if (fg > 0) _ = api.killpg(@intCast(fg), sig);
        if (fg <= 0 or (whole and fg != self.pid)) _ = api.killpg(self.pid, sig);
    }

    fn abort(self: *Relay) void {
        if (self.status != null) return;
        self.signal(p.SIGKILL, true);
        _ = api.kill(self.pid, p.SIGKILL);
        while (api.wait4(@intCast(self.pid), null, 0) == p.negErrno(.EINTR)) {}
    }

    fn shutdown(self: *Relay, sig: u32) !void {
        self.signal(sig, true);
        self.input_done = true;
        self.input.fill(0);
        if (self.deadline == null) self.deadline = try transcript.now() +| 500_000;
    }

    fn waitTime(self: *Relay) !i32 {
        const end = self.deadline orelse return -1;
        const left = end -| try transcript.now();
        if (left == 0) {
            if (self.status != null) return error.StalledOutput;
            self.signal(p.SIGKILL, true);
            self.deadline = try transcript.now() +| 500_000;
            return 500;
        }
        return @intCast((left + 999) / 1000);
    }

    fn collect(self: *Relay) !void {
        if (self.status != null) return;
        var status: i32 = 0;
        const pid = api.wait4(@intCast(self.pid), &status, p.WNOHANG | p.WUNTRACED);
        if (pid == 0 or pid == p.negErrno(.EINTR)) return;
        if (pid != self.pid) return error.Wait;
        if (status & 255 == 127) {
            if (self.deadline != null) {
                self.signal(p.SIGCONT, true);
                return;
            }
            try self.outer.restore();
            if (api.kill(@intCast(api.getpid()), p.SIGSTOP) != 0) return error.Stop;
            try self.outer.activate();
            try self.outer.resize(self.master);
            self.signal(p.SIGCONT, true);
            return;
        }
        self.status = cater.command.statusCode(status);
        self.input.fill(0);
        self.input_done = true;
        // A grandchild may retain the slave indefinitely. Only the bytes
        // already queued at the direct child's exit belong to this session.
        var queued: i32 = 0;
        if (api.ioctl(self.master, tty.FIONREAD, @intFromPtr(&queued)) < 0 or queued < 0) return error.Drain;
        self.tail = @intCast(queued);
    }

    fn handleSignals(self: *Relay) !void {
        var records: [8]p.SignalFdInfo = undefined;
        const n = cater.events.readSignals(self.signals, &records);
        if (n == p.negErrno(.EAGAIN) or n == p.negErrno(.EINTR)) return;
        if (n <= 0) return error.Signals;
        for (records[0..@intCast(n)]) |record| switch (record.signo) {
            p.SIGCHLD => {},
            p.SIGWINCH => if (self.status == null) try self.outer.resize(self.master),
            p.SIGTERM, p.SIGHUP => try self.shutdown(record.signo),
            p.SIGINT, p.SIGQUIT => self.signal(record.signo, false),
            p.SIGTSTP => self.signal(p.SIGSTOP, true),
            p.SIGPIPE, p.SIGXFSZ => return error.Output,
            else => {},
        };
    }

    fn receiveInput(self: *Relay) !void {
        const n = api.read(0, &self.input.storage);
        if (n == p.negErrno(.EAGAIN) or n == p.negErrno(.EINTR)) return;
        if (n < 0) return error.ReadInput;
        if (n > 0) {
            self.input.fill(@intCast(n));
            return;
        }
        self.input_done = true;
        if (self.outer.terminal) return self.shutdown(p.SIGHUP);
        var modes: tty.Termios = undefined;
        if (api.tcgetattr(self.master, &modes) != 0) return error.Terminal;
        // A PTY has no half-close. One EOF commits a partial canonical
        // line and another terminates the next read. Never feed raw data
        // to an application that disabled the EOF character.
        if (modes.canonical() and modes.cc[tty.VEOF] != 0) {
            @memset(self.input.storage[0..2], modes.cc[tty.VEOF]);
            self.input.fill(2);
        }
    }

    fn receiveOutput(self: *Relay) !void {
        const cap = if (self.status != null) @min(self.tail, self.output.storage.len) else self.output.storage.len;
        const n = api.read(self.master, self.output.storage[0..cap]);
        if (n == p.negErrno(.EINTR)) return;
        if (n == p.negErrno(.EAGAIN) and self.status == null) return;
        if (n == 0 or n == p.negErrno(.EIO)) {
            if (self.tail != 0) return error.Drain;
            self.disconnected = true;
            return;
        }
        if (n < 0) return error.ReadMaster;
        self.output.fill(@intCast(n));
        if (self.status != null) self.tail -= @intCast(n);
        try self.files.capture(self.output.pending());
        if (self.flush) try self.files.sync();
    }

    fn loop(self: *Relay) !u8 {
        while (true) {
            try self.collect();
            const output_pending = self.output.pending().len != 0;
            if (!output_pending and self.status != null) {
                if (self.tail == 0) return self.status.?;
                try self.receiveOutput();
                continue;
            }
            const live = !self.disconnected and self.status == null;
            const input_pending = self.input.pending().len != 0;
            var events: u16 = if (output_pending) 0 else p.POLLIN;
            if (input_pending) events |= p.POLLOUT;
            var fds = [_]p.PollFd{
                .{ .fd = self.signals, .events = p.POLLIN },
                .{ .fd = if (live and events != 0) self.master else -1, .events = events },
                .{ .fd = if (live and !input_pending and !self.input_done) 0 else -1, .events = p.POLLIN },
                .{ .fd = if (output_pending) 1 else -1, .events = p.POLLOUT },
            };
            const n = api.poll(&fds, try self.waitTime());
            if (n == p.negErrno(.EINTR) or n == 0) continue;
            if (n < 0) return error.Poll;
            for (fds) |fd| if (fd.revents & p.POLLNVAL != 0) return error.Descriptor;
            if (fds[0].revents != 0) {
                try self.handleSignals();
                continue;
            }
            if (fds[3].revents != 0) try self.output.display();
            const ready = fds[1].revents;
            if (!output_pending and ready & (p.POLLIN | p.POLLERR | p.POLLHUP) != 0) try self.receiveOutput();
            if (ready & (p.POLLHUP | p.POLLERR) != 0) {
                self.input.fill(0);
                self.input_done = true;
                continue;
            }
            if (ready & p.POLLOUT != 0) try self.input.send(self.master);
            if (fds[2].revents != 0) {
                try self.receiveInput();
                // Even a full PTY accepts unquoted flow control and flush
                // characters. Try once before waiting for general POLLOUT.
                try self.input.send(self.master);
            }
        }
    }

    /// Own the child from successful fork through terminal restoration.
    pub fn run(self: *Relay, append: bool) !u8 {
        defer _ = api.close(self.master);
        errdefer self.abort();
        if (api.fcntl(self.master, p.F_SETFL, p.O_NONBLOCK) != 0) return error.MasterFlags;
        try self.outer.activate();
        errdefer self.outer.restore() catch {};
        try self.files.begin(append);
        const result = try self.loop();
        try self.outer.restore();
        try self.files.sync();
        return result;
    }
};
