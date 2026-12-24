//! Layer 4 descriptor transfers. Retain both open descriptions across
//! waits, validate output offsets before I/O and charge only the prefix
//! accepted by the destination. Source reservations never span a pipe wait.

const std = @import("std");
const abi = @import("cater_abi").posix;
const copy = @import("../../memory/usercopy.zig");
const devfs = @import("../../fs/devfs.zig");
const vfs = @import("../../fs/vfs/mod.zig");
const pipe = vfs.pipe;
const Socket = @import("../../net/socket/mod.zig").Socket;
const local = @import("../../net/socket/local.zig");
const Process = @import("../../process/process.zig").Process;
const common = @import("common.zig");
const pipe_io = @import("pipe_io.zig");
const neg = abi.negErrno;
const splice_mask = abi.SPLICE_F_MOVE | abi.SPLICE_F_NONBLOCK | abi.SPLICE_F_MORE | abi.SPLICE_F_GIFT;

const Position = struct {
    address: u64,
    value: ?u64,

    fn load(proc: *Process, address: u64) !Position {
        if (address == 0) return .{ .address = 0, .value = null };
        const value = try copy.readUserValue(i64, proc.image.space, address);
        if (value < 0) return error.InvalidArgument;
        try pipe_io.probe(proc, address, @sizeOf(i64));
        return .{ .address = address, .value = @intCast(value) };
    }

    fn advance(self: Position, proc: *Process, n: usize) !void {
        const current = self.value orelse return;
        const next = current + n;
        try copy.writeUserValue(u64, proc.image.space, self.address, &next);
    }
};

const Request = struct {
    nr: u64,
    src: u64,
    dst: u64,
    input: u64 = 0,
    output: u64 = 0,
    count: u64,
    flags: u32 = 0,

    fn validate(self: Request, src: *vfs.FileObject, dst: *vfs.FileObject) !void {
        if (src.flags & abi.O_ACCMODE == abi.O_WRONLY or dst.flags & abi.O_ACCMODE == abi.O_RDONLY)
            return error.BadFd;
        const a = src.vnode;
        const b = dst.vnode;
        if (self.nr == abi.Sys.copy_file_range) {
            if (a.kind == .directory or b.kind == .directory) return error.IsADirectory;
            if (!a.hasByteOffsets() or !b.hasByteOffsets()) return error.InvalidArgument;
            if (dst.flags & abi.O_APPEND != 0) return error.BadFd;
            return;
        }
        if (dst.flags & abi.O_APPEND != 0) return error.InvalidArgument;
        if (self.nr == abi.Sys.sendfile) {
            if (!a.hasByteOffsets() or b.kind == .anonymous or a.ino == b.ino) return error.InvalidArgument;
            return;
        }
        if (self.nr == abi.Sys.tee and (a.kind != .fifo or b.kind != .fifo)) return error.InvalidArgument;
        if (a.kind != .fifo and b.kind != .fifo) return error.InvalidArgument;
        if (a.ino == b.ino) return error.InvalidArgument;
        if ((!a.hasByteOffsets() and self.input != 0) or (!b.hasByteOffsets() and self.output != 0)) return error.InvalidSeek;
        for ([_]*vfs.FileObject{ src, dst }) |file| {
            switch (file.vnode.kind) {
                .fifo => {},
                .file => if (!file.vnode.hasByteOffsets()) return error.InvalidArgument,
                .socket => {
                    const socket = Socket.fromFile(file) orelse return error.InvalidArgument;
                    if (socket.socketType() != abi.SOCK_STREAM) return error.InvalidArgument;
                },
                .char_dev => if (!devfs.isNullOrZero(file.vnode)) return error.InvalidArgument,
                else => return error.InvalidArgument,
            }
        }
    }

    fn perform(self: Request, proc: *Process) !usize {
        const src = try proc.fd_table.getRetained(common.castFd(self.src) orelse return error.BadFd);
        defer src.release();
        const dst = try proc.fd_table.getRetained(common.castFd(self.dst) orelse return error.BadFd);
        defer dst.release();
        try self.validate(src, dst);
        // A restart must preserve the original first argument. Check the
        // actual socket descriptions before releasing either reference.
        return self.move(proc, src, dst) catch |err| {
            if (err == error.Interrupted) {
                const timed_read = if (Socket.fromFile(src)) |s| s.receive_timeout.load(.monotonic) != 0 else false;
                const timed_write = if (Socket.fromFile(dst)) |s| s.send_timeout.load(.monotonic) != 0 else false;
                if (!timed_read and !timed_write)
                    @import("../../process/process.zig").currentTask().restart_arg = if (self.nr == abi.Sys.sendfile) self.dst else self.src;
            }
            return err;
        };
    }

    fn move(self: Request, proc: *Process, src: *vfs.FileObject, dst: *vfs.FileObject) !usize {
        const input = try Position.load(proc, self.input);
        const output = try Position.load(proc, self.output);
        if (self.count == 0) return 0;
        const page = try proc.ioBuffer();
        const buf = page[0..@min(self.count, page.len)];
        const no_wait = self.flags & abi.SPLICE_F_NONBLOCK != 0;
        const options = vfs.FileObject.Transfer{
            .input = input.value,
            .output = output.value,
            .requested = self.count,
            .ceiling = proc.limits.fsize.current(),
            .range = self.nr == abi.Sys.copy_file_range,
        };
        const n = switch (src.vnode.kind) {
            .file => try fromFile(src, dst, buf, options, no_wait),
            .fifo => if (dst.vnode.kind == .fifo)
                try pipe.forward(src.vnode, dst.vnode, buf, self.nr == abi.Sys.tee, no_wait)
            else
                try fromPipe(src, dst, buf, options, no_wait),
            .socket => try fromSocket(Socket.fromFile(src).?, dst.vnode, buf.len, no_wait),
            .char_dev => try pipe.submit(dst.vnode, buf[0..try src.read(buf)], false, no_wait),
            else => return error.InvalidArgument,
        };
        if (n > 0) {
            try input.advance(proc, n);
            try output.advance(proc, n);
        }
        return n;
    }
};

fn fromFile(src: *vfs.FileObject, dst: *vfs.FileObject, buf: []u8, options: vfs.FileObject.Transfer, no_wait: bool) !usize {
    while (true) {
        return src.transferTo(dst, buf, options) catch |err| {
            if (err != error.WouldBlock or dst.vnode.kind != .fifo) return err;
            _ = try pipe.writable(dst.vnode, 1, no_wait);
            continue;
        };
    }
}

fn fromPipe(src: *vfs.FileObject, dst: *vfs.FileObject, buf: []u8, options: vfs.FileObject.Transfer, no_wait: bool) !usize {
    var prefix = try pipe.borrow(src.vnode, buf, no_wait) orelse return 0;
    defer prefix.finish();
    prefix.accepted = if (Socket.fromFile(dst)) |socket|
        try socket.sendBytes(prefix.bytes, no_wait)
    else
        try dst.writeBounded(prefix.bytes, .{ .position = options.output, .ceiling = options.ceiling });
    return prefix.accepted;
}

// Both transports release their internal lock before delivery. An append
// race must cancel the receive without confusing a socket timeout with a
// full pipe. The next pass measures available space again.
fn deliver(node: *vfs.Vnode, bytes: []const u8) !void {
    _ = pipe.offer(node, bytes, true) catch |err| {
        if (err == error.WouldBlock) return error.PipeRace;
        return err;
    };
}

fn deliverLocal(node: *vfs.Vnode, data: local.Delivery) !void {
    try deliver(node, data.bytes);
}

fn fromSocket(socket: *Socket, dst: *vfs.Vnode, size: usize, no_wait: bool) !usize {
    while (true) {
        const room = try pipe.writable(dst, 1, no_wait);
        const len = @min(room, size);
        const timeout = socket.receive_timeout.load(.monotonic);
        const immediate = no_wait or socket.nonblocking.load(.monotonic);
        if (socket.localEndpoint()) |ep| {
            const n = ep.receive(len, false, immediate, timeout, dst, deliverLocal) catch |err| {
                if (err == error.PipeRace) continue;
                return err;
            };
            return n orelse 0;
        }
        return socket.receiveStream(len, timeout, immediate, false, dst, deliver) catch |err| {
            if (err == error.PipeRace) continue;
            return err;
        };
    }
}

/// Normalize Linux argument order before touching any user address.
pub noinline fn dispatch(proc: *Process, nr: u64, args: [6]u64) i64 {
    const flags: u32 = switch (nr) {
        abi.Sys.sendfile => 0,
        abi.Sys.tee, abi.Sys.vmsplice => @truncate(args[3]),
        else => @truncate(args[5]),
    };
    if (flags & ~splice_mask != 0 or (nr == abi.Sys.copy_file_range and flags != 0)) return neg(.EINVAL);
    if (nr == abi.Sys.vmsplice) return pipe_io.vmsplice(proc, args[0], args[1], args[2], flags);
    const request: Request = switch (nr) {
        abi.Sys.sendfile => .{ .nr = nr, .src = args[1], .input = args[2], .dst = args[0], .count = args[3] },
        abi.Sys.tee => .{ .nr = nr, .src = args[0], .dst = args[1], .count = args[2], .flags = flags },
        else => .{ .nr = nr, .src = args[0], .input = args[1], .dst = args[2], .output = args[3], .count = args[4], .flags = flags },
    };
    if (request.count == 0 and (nr == abi.Sys.tee or nr == abi.Sys.splice)) return 0;
    return @intCast(request.perform(proc) catch |err| return common.writeError(proc, err));
}
