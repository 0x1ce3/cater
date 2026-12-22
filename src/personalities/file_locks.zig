//! Layer 4 Linux flock and fcntl record locks. Resolve offsets once per
//! request, then wait without holding cursor, descriptor or registry locks.
//! A retained description keeps OFD and flock ownership stable across dup.

const std = @import("std");
const p = @import("../abi/posix.zig");
const io_wait = @import("../ke/sync/io_wait.zig");
const copy = @import("../mm/usercopy.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const File = @import("../subsystems/vfs/file_object.zig").FileObject;
const state = @import("../subsystems/vfs/lock_state.zig");
const registry = @import("../subsystems/vfs/advisory.zig");
const common = @import("posix_common.zig");

fn owner(proc: *Process, file: *File, kind: state.Kind) state.Owner {
    return .{
        .kind = kind,
        .key = if (kind == .posix) @intFromPtr(&proc.fd_table) else @intFromPtr(file),
        .pid = proc.pid,
    };
}

fn acquire(proc: *Process, fd: u32, file: *File, request: state.Record, blocking: bool) !i64 {
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        defer waiter.cancel();
        const token: ?usize = if (blocking) @intFromPtr(&waiter) else null;
        if (blocking) registry.watch(&waiter, request.ino);
        const granted = if (request.owner.kind == .posix)
            try proc.fd_table.lockRecord(fd, file, request, token)
        else
            try registry.attempt(request, token);
        if (granted) return 0;
        defer registry.cancel(token.?);
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

/// Change a whole-file BSD lock. O_NONBLOCK has no effect on flock.
pub noinline fn flock(proc: *Process, raw_fd: u64, operation: u32) !i64 {
    const fd = common.castFd(raw_fd) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    if (!file.vnode.hasByteOffsets() and file.vnode.kind != .directory) return error.InvalidArgument;
    const mode: state.Mode = switch (operation & ~p.LOCK_NB) {
        p.LOCK_SH => .read,
        p.LOCK_EX => .write,
        p.LOCK_UN => .unlock,
        else => return error.InvalidArgument,
    };
    return acquire(proc, fd, file, .{
        .ino = file.vnode.ino,
        .owner = owner(proc, file, .flock),
        .mode = mode,
    }, operation & p.LOCK_NB == 0 and mode != .unlock);
}

/// Decode an absolute or relative request. Queries preserve caller fields
/// on a miss, changing only l_type to F_UNLCK. A hit reports SEEK_SET.
pub noinline fn record(proc: *Process, fd: u32, file: *File, command: u64, address: u64) !i64 {
    if (!file.vnode.hasByteOffsets() and file.vnode.kind != .directory) return error.InvalidArgument;
    const kind: state.Kind = if (command >= p.F_OFD_GETLK) .ofd else .posix;
    const query = command == p.F_GETLK or command == p.F_OFD_GETLK;
    var input = try copy.readUserValue(p.Flock, proc.image.space, address);
    if (kind == .ofd and input.l_pid != 0) return error.InvalidArgument;
    const mode: state.Mode = switch (input.l_type) {
        p.F_RDLCK => .read,
        p.F_WRLCK => .write,
        p.F_UNLCK => if (query) return error.InvalidArgument else .unlock,
        else => return error.InvalidArgument,
    };
    const base: u64 = switch (input.l_whence) {
        p.SEEK_SET => 0,
        p.SEEK_CUR => file.cursorPosition(),
        p.SEEK_END => file.stat().size,
        else => return error.InvalidArgument,
    };
    const request = state.Record{
        .ino = file.vnode.ino,
        .owner = owner(proc, file, kind),
        .mode = mode,
        .range = try state.Range.resolve(base, input.l_start, input.l_len),
    };
    if (query) {
        if (registry.query(request)) |hit| {
            input = .{
                .l_type = if (hit.mode == .read) p.F_RDLCK else p.F_WRLCK,
                .l_start = @intCast(hit.range.first),
                .l_len = hit.range.length(),
                .l_pid = hit.visiblePid(),
            };
        } else input.l_type = p.F_UNLCK;
        try copy.writeUserValue(p.Flock, proc.image.space, address, &input);
        return 0;
    }
    const access = file.flags & p.O_ACCMODE;
    if ((mode == .read and access == p.O_WRONLY) or (mode == .write and access == p.O_RDONLY))
        return error.BadFd;
    const wait = command == p.F_SETLKW or command == p.F_OFD_SETLKW;
    return acquire(proc, fd, file, request, wait and mode != .unlock);
}
