//! Layer 4 Linux pipe vectors. Import the table once and stage payloads
//! outside the pipe lock. A failed delivery releases the source prefix
//! unchanged, including faults in a later vector or a second user page.

const std = @import("std");
const frame = @import("../../memory/frame.zig");
const copy = @import("../../memory/usercopy.zig");
const abi = @import("cater_abi").posix;
const Process = @import("../../process/process.zig").Process;
const vfs = @import("../../fs/vfs/mod.zig");
const pipe = vfs.pipe;
const common = @import("common.zig");
const neg = abi.negErrno;

/// Check every page of a small writable result before publishing data.
/// The final copy still checks the mapping in case another task remaps it.
pub fn probe(proc: *Process, va: u64, len: usize) !void {
    if (len == 0) return;
    const last = std.math.add(u64, va, len - 1) catch return error.BadUserPointer;
    const page = @import("../../memory/addr.zig").page_size;
    var address = va;
    while (true) {
        const pa = proc.image.space.pinUserPageForCopy(address, true) orelse return error.BadUserPointer;
        _ = frame.decRef(pa);
        if (address / page == last / page) return;
        address = (address / page + 1) * page;
    }
}

fn receive(proc: *Process, node: *vfs.Vnode, vectors: []const abi.IoVec, buf: []u8, no_wait: bool) !usize {
    for (vectors) |v| {
        if (v.iov_len == 0) continue;
        try probe(proc, v.iov_base, 1);
        break;
    }
    var prefix = try pipe.borrow(node, buf, no_wait) orelse return 0;
    defer prefix.finish();
    inline for (.{ true, false }) |check| {
        var data = prefix.bytes;
        for (vectors) |v| {
            if (data.len == 0) break;
            const n = @min(v.iov_len, data.len);
            if (n == 0) continue;
            if (check) {
                try probe(proc, v.iov_base, n);
            } else {
                try copy.copyToUser(proc.image.space, v.iov_base, data[0..n]);
            }
            data = data[n..];
        }
    }
    prefix.accepted = prefix.bytes.len;
    return prefix.accepted;
}

const Input = struct {
    vectors: []const abi.IoVec,
    skip: usize = 0,

    fn gather(self: *Input, proc: *Process, buf: []u8) !void {
        var rest = buf;
        while (rest.len != 0) {
            const v = self.vectors[0];
            const n = @min(v.iov_len - self.skip, rest.len);
            if (n != 0) {
                const va = std.math.add(u64, v.iov_base, self.skip) catch return error.BadUserPointer;
                try copy.copyFromUser(proc.image.space, rest[0..n], va);
                self.skip += n;
                rest = rest[n..];
            }
            if (self.skip == v.iov_len) {
                self.vectors = self.vectors[1..];
                self.skip = 0;
            }
        }
    }
};

/// A single page can contain many vectors. Preserve PIPE_BUF atomicity for
/// write and writev, and return one bounded prefix for vmsplice or reads.
pub noinline fn transfer(proc: *Process, file: *vfs.FileObject, writing: bool, vectors: []const abi.IoVec, splice_flags: ?u32) i64 {
    if (writing != (file.flags & abi.O_ACCMODE == abi.O_WRONLY)) return neg(.EBADF);
    var count: usize = 0;
    for (vectors) |v| {
        if (v.iov_len > std.math.maxInt(i64) - count) return neg(.EINVAL);
        count += v.iov_len;
    }
    if (count == 0) return 0;
    const buf = proc.ioBuffer() catch return neg(.ENOMEM);
    const no_wait = (splice_flags orelse 0) & abi.SPLICE_F_NONBLOCK != 0;
    if (!writing) return @intCast(receive(proc, file.vnode, vectors, buf[0..@min(buf.len, count)], no_wait) catch |err| return common.mapError(err));
    const atomic = splice_flags == null and count <= abi.PIPE_BUF;
    const limit = @min(count, if (splice_flags != null) buf.len else 16 * 1024 * 1024);
    var input = Input{ .vectors = vectors };
    var done: usize = 0;
    while (done < limit) {
        const chunk = buf[0..@min(buf.len, limit - done)];
        input.gather(proc, chunk) catch |err| return if (done != 0) @intCast(done) else common.mapError(err);
        var rest = chunk;
        while (rest.len > 0) {
            const n = pipe.submit(file.vnode, rest, atomic, no_wait) catch |err| return if (done != 0) @intCast(done) else common.mapError(err);
            done += n;
            if (splice_flags != null) return @intCast(done);
            rest = rest[n..];
        }
    }
    return @intCast(done);
}

/// The descriptor direction determines the direction of the vector.
pub noinline fn vmsplice(proc: *Process, fd: u64, table: u64, len: u64, flags: u32) i64 {
    const file = proc.fd_table.getRetained(common.castFd(fd) orelse return neg(.EBADF)) catch |err| return common.mapError(err);
    defer file.release();
    if (file.vnode.kind != .fifo) return neg(.EBADF);
    var storage: [64]abi.IoVec = undefined;
    if (len > storage.len) return neg(.EINVAL);
    if (len == 0) return 0;
    const vectors = storage[0..len];
    copy.copyFromUser(proc.image.space, std.mem.sliceAsBytes(vectors), table) catch |err| return common.mapError(err);
    return transfer(proc, file, file.flags & abi.O_ACCMODE == abi.O_WRONLY, vectors, flags);
}
