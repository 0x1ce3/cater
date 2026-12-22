//! Userspace tail on nonseekable streams. A private chain of anonymous
//! mappings keeps only the trailing records. No input is spooled to disk.
//! The owner releases consumed chunks immediately, including on errors.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const p = cater.abi.posix;
const syntax = @import("tail_args.zig");

const Chunk = struct {
    next: ?*Chunk,
    start: usize,
    end: usize,
    data: [16384 - 3 * @sizeOf(usize)]u8,

    fn create() !*Chunk {
        const addr = api.mmap(0, @sizeOf(Chunk), p.PROT_READ | p.PROT_WRITE, p.MAP_PRIVATE | p.MAP_ANONYMOUS, -1, 0);
        if (addr <= 0) return error.BufferAllocationFailed;
        const self: *Chunk = @ptrFromInt(@as(usize, @intCast(addr)));
        self.next = null;
        self.start = 0;
        self.end = 0;
        return self;
    }
};

const Window = struct {
    head: ?*Chunk = null,
    last: ?*Chunk = null,
    units: u64 = 0,

    fn pop(self: *Window) void {
        const chunk = self.head.?;
        self.head = chunk.next;
        if (self.head == null) self.last = null;
        _ = api.munmap(@intFromPtr(chunk), @sizeOf(Chunk));
    }

    fn trim(self: *Window, plan: syntax.Plan) void {
        if (self.units <= plan.count) return;
        var excess = self.units - plan.count;
        while (excess > 0) {
            const chunk = self.head.?;
            const rest = syntax.skip(plan.unit, &excess, chunk.data[chunk.start..chunk.end]);
            chunk.start = chunk.end - rest.len;
            if (rest.len == 0) self.pop();
        }
        self.units = plan.count;
    }

    fn push(self: *Window, plan: syntax.Plan, buf: []const u8) !void {
        var rest = buf;
        while (rest.len != 0) {
            if (self.last == null or self.last.?.end == self.last.?.data.len) {
                const chunk = try Chunk.create();
                if (self.last) |prev| prev.next = chunk else self.head = chunk;
                self.last = chunk;
            }
            const last = self.last.?;
            const n = @min(rest.len, last.data.len - last.end);
            @memcpy(last.data[last.end..][0..n], rest[0..n]);
            last.end += n;
            self.units += if (plan.unit == .bytes) n else std.mem.count(u8, rest[0..n], "\n");
            self.trim(plan);
            rest = rest[n..];
        }
    }

    fn finish(self: *Window, plan: syntax.Plan) !void {
        const tail = self.last orelse return;
        if (plan.unit == .lines and tail.data[tail.end - 1] != '\n') {
            self.units += 1;
            self.trim(plan);
        }
        while (self.head) |chunk| {
            try cater.io.writeFully(1, chunk.data[chunk.start..chunk.end]);
            self.pop();
        }
    }
};

/// Beginning-relative counts stream directly. A suffix waits for EOF.
pub fn show(fd: i32, plan: syntax.Plan) !void {
    if (!plan.from_start and plan.count == 0) return;
    var window: Window = .{};
    defer while (window.head != null) window.pop();
    var remaining = plan.count -| 1;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = api.read(fd, &buf);
        if (n == p.negErrno(.EINTR)) continue;
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        const part = buf[0..@intCast(n)];
        if (plan.from_start) {
            try cater.io.writeFully(1, syntax.skip(plan.unit, &remaining, part));
        } else {
            try window.push(plan, part);
        }
    }
    try window.finish(plan);
}
