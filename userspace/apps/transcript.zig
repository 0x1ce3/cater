//! Userspace transcript I/O. A single writer owns both regular files.
//! Keep raw output and timing offsets together. Readers preflight the
//! whole timing stream in bounded memory before emitting the first byte.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const fmt = @import("recording.zig");

/// Read the monotonic clock in the same units as a timing record.
pub fn now() !u64 {
    var ts: p.Timespec = undefined;
    if (api.clockGettime(p.CLOCK_MONOTONIC, &ts) != 0) return error.Clock;
    return ts.waitMicros();
}

fn sleepUntil(deadline: u64) !void {
    const ts = p.Timespec{
        .tv_sec = @intCast(deadline / std.time.us_per_s),
        .tv_nsec = @intCast(deadline % std.time.us_per_s * std.time.ns_per_us),
    };
    while (true) {
        const rc = api.clockNanosleep(p.CLOCK_MONOTONIC, p.TIMER_ABSTIME, &ts, null);
        if (rc == 0) return;
        if (rc != p.negErrno(.EINTR)) return error.Sleep;
    }
}

fn read(fd: i32, buf: []u8) !usize {
    while (true) {
        const n = api.read(fd, buf);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.Read;
        return @intCast(n);
    }
}

const File = struct {
    fd: i32,
    stat: p.Stat,
    length: i64,

    fn same(self: File, other: p.Stat) bool {
        return self.stat.st_dev == other.st_dev and self.stat.st_ino == other.st_ino;
    }

    fn open(path: [:0]const u8, writing: bool) !File {
        const access = if (writing) p.O_RDWR | p.O_CREAT else p.O_RDONLY;
        const result = api.open(path, access | p.O_CLOEXEC | p.O_NOCTTY | p.O_NONBLOCK, 0o600);
        if (result < 0) return error.Open;
        const fd: i32 = @intCast(result);
        errdefer _ = api.close(fd);
        var st: p.Stat = undefined;
        if (api.fstat(fd, &st) != 0 or st.st_size < 0 or st.st_mode & p.S_IFMT != p.S_IFREG)
            return error.RegularFileRequired;
        const file = File{ .fd = fd, .stat = st, .length = st.st_size };
        // Path spellings can differ even on the same in-memory filesystem.
        for (0..3) |i| {
            const stream: i32 = @intCast(i);
            if (!writing and stream == 0) continue;
            var info: p.Stat = undefined;
            if (fd != stream and api.fstat(stream, &info) == 0 and file.same(info)) return error.StreamAlias;
        }
        return file;
    }

    fn start(self: *File, append: bool) !void {
        if (!append and self.length != 0) {
            if (api.ftruncate(self.fd, 0) != 0) return error.Truncate;
            self.length = 0;
        }
        if (api.lseek(self.fd, self.length, p.SEEK_SET) != self.length) return error.Seek;
    }

    fn rewind(self: File) !void {
        if (api.lseek(self.fd, 0, p.SEEK_SET) != 0) return error.Seek;
    }

    fn restore(self: File) bool {
        return api.ftruncate(self.fd, self.length) == 0;
    }
};

const Lines = struct {
    fd: i32,
    storage: [1024]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn next(self: *Lines) !?fmt.Frame {
        var line: [80]u8 = undefined;
        var used: usize = 0;
        while (true) {
            if (self.start == self.end) {
                self.end = try read(self.fd, &self.storage);
                self.start = 0;
                if (self.end == 0) return if (used == 0) null else error.TruncatedTiming;
            }
            const byte = self.storage[self.start];
            self.start += 1;
            if (byte == '\n')
                return fmt.Frame.parse(std.mem.trimEnd(u8, line[0..used], "\r")) catch return error.InvalidTiming;
            if (used == line.len) return error.LongTimingLine;
            line[used] = byte;
            used += 1;
        }
    }
};

fn copy(fd: i32, size: u64) !void {
    var scratch: [4096]u8 = undefined;
    var left = size;
    while (left != 0) {
        const n = try read(fd, scratch[0..@min(left, scratch.len)]);
        if (n == 0) return error.TruncatedOutput;
        try cater.io.writeFully(1, scratch[0..n]);
        left -= n;
    }
}

/// Both descriptors are close-on-exec and belong to the caller.
pub const Transcript = struct {
    data: File,
    timing: ?File,
    previous: u64 = 0,

    fn open(output: [:0]const u8, timing: ?[:0]const u8, writing: bool) !Transcript {
        var files = Transcript{ .data = try File.open(output, writing), .timing = null };
        errdefer files.close();
        if (timing) |path| {
            const clock = try File.open(path, writing);
            files.timing = clock;
            if (files.data.same(clock.stat)) return error.SameFile;
        }
        return files;
    }

    /// Release both descriptors even if the last write failed.
    pub fn close(self: *Transcript) void {
        _ = api.close(self.data.fd);
        if (self.timing) |file| _ = api.close(file.fd);
    }

    fn scan(self: Transcript, cfg: fmt.Replay, start: ?u64) !fmt.Summary {
        var lines = Lines{ .fd = self.timing.?.fd };
        var summary = fmt.Summary{};
        const size: u64 = @intCast(self.data.length);
        while (try lines.next()) |frame| {
            const elapsed = summary.play_us;
            try summary.add(frame, size, cfg);
            if (start) |base| {
                // Absolute deadlines avoid accumulating terminal write latency.
                if (elapsed != summary.play_us) try sleepUntil(try std.math.add(u64, base, summary.play_us));
                try copy(self.data.fd, frame.bytes);
            }
        }
        if (summary.bytes != size) return error.SizeMismatch;
        return summary;
    }

    /// Check the entire recording before the optional playback pass.
    pub fn play(cfg: fmt.Replay) !fmt.Summary {
        var files = try open(cfg.output, cfg.timing, false);
        defer files.close();
        const summary = try files.scan(cfg, null);
        if (!cfg.check) {
            const start = try now();
            _ = try std.math.add(u64, start, summary.play_us);
            try files.timing.?.rewind();
            const result = try files.scan(cfg, start);
            if (!std.meta.eql(result, summary)) return error.ChangedDuringReplay;
        }
        return summary;
    }

    /// Open both files and check append boundaries before any truncation.
    pub fn prepare(cfg: fmt.Record) !Transcript {
        var files = try open(cfg.output, cfg.timing, true);
        errdefer files.close();
        if (cfg.append and files.timing != null)
            _ = try files.scan(.{ .timing = cfg.timing.? }, null);
        return files;
    }

    /// Delay replacement until terminal setup and fork have succeeded.
    pub fn begin(self: *Transcript, append: bool) !void {
        self.previous = try now();
        try self.data.start(append);
        if (self.timing) |*file| try file.start(append);
    }

    /// Commit only complete chunks. A short write followed by an error can
    /// affect either file, including the timing entry for a successful block.
    pub fn capture(self: *Transcript, bytes: []const u8) !void {
        const time = try now();
        self.writeChunk(bytes, time -| self.previous) catch |err| {
            const data_ok = self.data.restore();
            const timing_ok = if (self.timing) |file| file.restore() else true;
            if (!data_ok or !timing_ok) return error.RollbackFailed;
            return err;
        };
        self.previous = time;
    }

    fn writeChunk(self: *Transcript, bytes: []const u8, us: u64) !void {
        try cater.io.writeFully(self.data.fd, bytes);
        if (self.timing) |*file| {
            var line: [64]u8 = undefined;
            const frame = fmt.Frame{ .us = us, .bytes = bytes.len };
            const encoded = try frame.encode(&line);
            try cater.io.writeFully(file.fd, encoded);
            file.length += @intCast(encoded.len);
        }
        self.data.length += @intCast(bytes.len);
    }

    /// Report writeback errors for each regular file.
    pub fn sync(self: Transcript) !void {
        if (api.fsync(self.data.fd) != 0) return error.SyncOutput;
        if (self.timing) |file| if (api.fsync(file.fd) != 0) return error.SyncTiming;
    }
};
