//! Layer 4 shared Linux return values and descriptor publication. Callers
//! keep files retained across usercopy and never hold the descriptor lock
//! while accessing userspace.

const std = @import("std");
const mm_usercopy = @import("../mm/usercopy.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const vfs = @import("../subsystems/vfs/mod.zig");
const FileObject = @import("../subsystems/vfs/file_object.zig").FileObject;
const posix = @import("../abi/posix.zig");
const fd_table_mod = @import("../subsystems/proc/fd_table.zig");
const negErrno = posix.negErrno;

/// Convert a Linux descriptor argument without truncating a negative or wide value.
pub fn castFd(raw: u64) ?u32 {
    const signed: i64 = @bitCast(raw);
    if (signed < 0 or signed >= fd_table_mod.max_fds) return null;
    return @intCast(signed);
}

/// Linux ignores the base descriptor for absolute paths. Relative walks
/// retain a vnode under the descriptor lock and drop the lock before I/O.
pub fn pathBase(proc: *Process, raw: u64, path: []const u8) !?*vfs.Vnode {
    if (path.len != 0 and path[0] == '/') return null;
    if (@as(i32, @truncate(@as(i64, @bitCast(raw)))) == posix.AT_FDCWD) return proc.retainCwd();
    const fd = castFd(raw) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    if (path.len != 0 and file.vnode.kind != .directory) return error.NotADirectory;
    file.vnode.retain();
    return file.vnode;
}

/// Install a pipe or socket pair only after both numbers reach the caller.
pub fn publishPair(proc: *Process, address: u64, files: [2]*FileObject, cloexec: bool) !i64 {
    var fds: [2]u32 = undefined;
    const count = proc.fd_table.reserveMany(&fds);
    errdefer proc.fd_table.finishMany(fds[0..count], null, false);
    if (count != 2) return error.TooManyOpenFiles;
    try mm_usercopy.copyToUser(proc.image.space, address, std.mem.asBytes(&fds));
    proc.fd_table.finishMany(&fds, &files, cloexec);
    return 0;
}

/// Install the temporary mask shared by Linux multiplexing calls. Trap
/// return restores the original mask, including on interruption and errors.
pub fn waitMask(proc: *Process, address: u64, size: u64) !void {
    if (address == 0) return;
    if (size != @sizeOf(u64)) return error.InvalidArgument;
    const set = try mm_usercopy.readUserValue(u64, proc.image.space, address);
    @import("../subsystems/proc/process.zig").signal.setMask(proc, set, true);
}

/// Anchor one relative timespec before the first scan to avoid extending
/// the timeout after a notification that does not satisfy the predicate.
pub fn waitDeadline(proc: *Process, address: u64) !u64 {
    if (address == 0) return std.math.maxInt(u64);
    const ts = try mm_usercopy.readUserValue(posix.Timespec, proc.image.space, address);
    return @import("../ke/time.zig").uptimeUs() +| try ts.waitMicros();
}

/// A size violation targets the writing thread only when no bytes were committed.
pub fn writeError(proc: *Process, err: anyerror) i64 {
    if (err != error.FileSizeLimit) return mapError(err);
    const processes = @import("../subsystems/proc/process.zig");
    processes.signal.sendThread(proc.pid, processes.currentTask().tid, .{ .sig = posix.SIGXFSZ, .code = 128 }) catch {};
    return negErrno(.EFBIG);
}

/// Translate kernel failures to the negative errno used by Linux syscalls.
pub fn mapError(err: anyerror) i64 {
    return switch (err) {
        error.Interrupted => negErrno(.EINTR),
        error.BadUserPointer => negErrno(.EFAULT),
        error.NameTooLong => negErrno(.ENAMETOOLONG),
        error.NotFound => negErrno(.ENOENT),
        error.LinkLoop => negErrno(.ELOOP),
        error.NotTerminal => negErrno(.ENOTTY),
        error.CrossDevice => negErrno(.EXDEV),
        error.FileTooLarge => negErrno(.EFBIG),
        error.AlreadyExists => negErrno(.EEXIST),
        error.NotADirectory => negErrno(.ENOTDIR),
        error.IsADirectory => negErrno(.EISDIR),
        error.NotEmpty => negErrno(.ENOTEMPTY),
        error.ReadOnlyFs => negErrno(.EROFS),
        error.Busy => negErrno(.EBUSY),
        error.NoLocks => negErrno(.ENOLCK),
        error.Deadlock => negErrno(.EDEADLK),
        error.IoError => negErrno(.EIO),
        error.NoSpace => negErrno(.ENOSPC),
        error.InvalidArgument, error.InvalidPath, error.InvalidRange, error.InvalidAlignment, error.InvalidAddress => negErrno(.EINVAL),
        error.InvalidSeek => negErrno(.ESPIPE),
        error.FileOffsetOverflow => negErrno(.EOVERFLOW),
        error.BrokenPipe, error.PeerClosed, error.Overrun => negErrno(.EPIPE),
        error.AlreadyConnected => negErrno(.EISCONN),
        error.InProgress => negErrno(.EINPROGRESS),
        error.AlreadyConnecting => negErrno(.EALREADY),
        error.NotConnected => negErrno(.ENOTCONN),
        error.SocketPath, error.NoTerminal, error.InvalidLogSeek => negErrno(.ENXIO),
        error.ProtocolType => negErrno(.EPROTOTYPE),
        error.TooManyReferences => negErrno(.ETOOMANYREFS),
        error.PeerFiltered => negErrno(.EPERM),
        error.SocketOperationUnsupported, error.WatchUnsupported => negErrno(.EOPNOTSUPP),
        error.AddressFamilyUnsupported => negErrno(.EAFNOSUPPORT),
        error.AddressInUse => negErrno(.EADDRINUSE),
        error.AddressNotAvailable => negErrno(.EADDRNOTAVAIL),
        error.MessageTooLarge => negErrno(.EMSGSIZE),
        error.DestinationRequired => negErrno(.EDESTADDRREQ),
        error.NoBufferSpace => negErrno(.ENOBUFS),
        error.ConnectionReset => negErrno(.ECONNRESET),
        error.ConnectionRefused => negErrno(.ECONNREFUSED),
        error.TimedOut => negErrno(.ETIMEDOUT),
        error.WouldBlock => negErrno(.EAGAIN),
        error.NoDevice => negErrno(.ENODEV),
        error.NetworkUnreachable => negErrno(.ENETUNREACH),
        error.HostUnreachable => negErrno(.EHOSTUNREACH),
        error.PermissionDenied, error.AccessDenied => negErrno(.EACCES),
        error.InvalidCredentials, error.NotPollable => negErrno(.EPERM),
        error.DescriptorCycle => negErrno(.ELOOP),
        error.BadFd => negErrno(.EBADF),
        error.TooManyOpenFiles => negErrno(.EMFILE),
        error.OutOfMemory, error.OutOfVirtualSpace, error.ProcessTableFull => negErrno(.ENOMEM),
        error.NoChild => negErrno(.ECHILD),
        error.NoProcess => negErrno(.ESRCH),
        error.GroupDenied => negErrno(.EPERM),
        error.TooManyArguments, error.StackOverflow => negErrno(.E2BIG),
        error.InvalidElf, error.UnsupportedArch, error.WxViolation, error.SegmentOutOfBounds => negErrno(.ENOEXEC),
        else => negErrno(.EINVAL),
    };
}
