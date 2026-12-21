//! Userspace directory iteration. Each frame owns one buffer and borrows its
//! parent until the visitor returns. No global state or recursive stack growth.

const std = @import("std");
const abi = @import("cater_abi").posix;
const api = @import("posix.zig");

/// A single-directory cursor. Returned names expire on the next refill.
pub const Iterator = struct {
    // The longest Cater record occupies alignForward(19 + 128 + 1, 8) bytes.
    buf: [256]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    /// Skip dot entries and return null only on a clean end of directory.
    pub fn next(self: *Iterator, fd: i32) !?abi.Dirent {
        while (true) {
            if (self.start == self.end) {
                const n = api.getdents64(fd, &self.buf);
                if (n < 0) return error.DirectoryReadFailed;
                if (n == 0) return null;
                self.start = 0;
                self.end = @intCast(n);
            }
            var bytes: []const u8 = self.buf[self.start..self.end];
            const entry = (try abi.Dirent.next(&bytes)) orelse return error.InvalidRecord;
            self.start = self.end - bytes.len;
            if (!std.mem.eql(u8, entry.name, ".") and !std.mem.eql(u8, entry.name, "..")) return entry;
        }
    }
};

/// Open a directory relative to another descriptor or AT_FDCWD.
pub fn open(base: i32, name: [*:0]const u8) !i32 {
    const fd = api.openat(base, name, abi.O_RDONLY | abi.O_DIRECTORY, 0);
    if (fd < 0) return error.DirectoryOpenFailed;
    return @intCast(fd);
}

/// Last nonempty component of a command argument, ignoring trailing slashes.
pub fn basename(path: []const u8) []const u8 {
    const clean = std.mem.trimEnd(u8, path, "/");
    return if (std.mem.lastIndexOfScalar(u8, clean, '/')) |i| clean[i + 1 ..] else clean;
}

const Frame = struct {
    dir: i32,
    output: ?i32,
    iter: Iterator = .{},
    len: usize,

    fn close(self: Frame) void {
        _ = api.close(self.dir);
        if (self.output) |fd| _ = api.close(fd);
    }
};

/// Visit children in preorder. Root descriptors are borrowed. A directory
/// visitor may return an owned output descriptor for paired tree operations.
/// Paths are for display only. Lookups always use a single component.
/// Visitors with DirectoryState can snapshot each input before enumeration
/// and apply it on exit after all its children have been published.
pub fn walk(root: i32, label: []const u8, output: ?i32, visitor: anytype) !void {
    // With 64 descriptors this leaves room for I/O and standard streams.
    var frames: [24]Frame = undefined;
    const Visitor = @TypeOf(visitor);
    const State = if (@hasDecl(Visitor, "DirectoryState")) Visitor.DirectoryState else void;
    var states: [frames.len]State = undefined;
    var path: [4096]u8 = undefined;
    if (label.len > path.len) return error.PathTooLong;
    @memcpy(path[0..label.len], label);
    frames[0] = .{ .dir = root, .output = output, .len = label.len };
    if (State != void) states[0] = try visitor.enter(root);
    var depth: usize = 0;
    defer while (depth > 0) : (depth -= 1) frames[depth].close();
    while (true) {
        const frame = &frames[depth];
        const entry = (try frame.iter.next(frame.dir)) orelse {
            if (State != void) try visitor.leave(frame.output, states[depth]);
            if (depth == 0) break;
            frame.close();
            depth -= 1;
            continue;
        };
        const slash = frame.len == 0 or path[frame.len - 1] != '/';
        const start = frame.len + @as(usize, @intFromBool(slash));
        const len = start + entry.name.len;
        if (len > path.len) return error.PathTooLong;
        if (slash) path[frame.len] = '/';
        @memcpy(path[start..len], entry.name);
        if (entry.kind != abi.DT_DIR) {
            try visitor.file(frame.dir, frame.output, entry, path[0..len]);
            continue;
        }
        if (depth + 1 == frames.len) return error.TreeTooDeep;
        const child = try open(frame.dir, entry.name.ptr);
        errdefer _ = api.close(child);
        if (State != void) states[depth + 1] = try visitor.enter(child);
        const dest = try visitor.directory(child, frame.output, entry, path[0..len]);
        depth += 1;
        frames[depth] = .{ .dir = child, .output = dest, .len = len };
    }
}
