//! Layer 4 shared Linux return values and descriptor publication. Callers
//! keep files retained across usercopy and never hold the descriptor lock
//! while accessing userspace.

const std = @import("std");
const mm_usercopy = @import("../mm/usercopy.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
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

/// Install a pipe or socket pair only after both numbers reach the caller.
pub fn publishPair(proc: *Process, address: u64, files: [2]*FileObject, cloexec: bool) !i64 {
    var fds: [2]u32 = undefined;
    const count = proc.fd_table.reserveMany(&fds);
    errdefer proc.fd_table.finishMany(fds[0..count], null, false);
    if (count != 2) return error.TooManyOpenFiles;
    try mm_usercopy.copyToUser(proc.address_space, address, std.mem.asBytes(&fds));
    proc.fd_table.finishMany(&fds, &files, cloexec);
    return 0;
}

/// Translate kernel failures to the negative errno used by Linux syscalls.
pub fn mapError(err: anyerror) i64 {
    return switch (err) {
        error.Interrupted => negErrno(.EINTR),
        error.BadUserPointer => negErrno(.EFAULT),
        error.NameTooLong => negErrno(.ENAMETOOLONG),
        error.NotFound => negErrno(.ENOENT),
        error.CrossDevice => negErrno(.EXDEV),
        error.AlreadyExists => negErrno(.EEXIST),
        error.NotADirectory => negErrno(.ENOTDIR),
        error.IsADirectory => negErrno(.EISDIR),
        error.NotEmpty => negErrno(.ENOTEMPTY),
        error.ReadOnlyFs => negErrno(.EROFS),
        error.Busy => negErrno(.EBUSY),
        error.IoError => negErrno(.EIO),
        error.NoSpace => negErrno(.ENOSPC),
        error.InvalidArgument, error.InvalidPath, error.InvalidRange, error.InvalidAlignment, error.InvalidAddress => negErrno(.EINVAL),
        error.InvalidSeek => negErrno(.ESPIPE),
        error.BrokenPipe, error.PeerClosed => negErrno(.EPIPE),
        error.AlreadyConnected => negErrno(.EISCONN),
        error.InProgress => negErrno(.EINPROGRESS),
        error.AlreadyConnecting => negErrno(.EALREADY),
        error.NotConnected => negErrno(.ENOTCONN),
        error.SocketPath => negErrno(.ENXIO),
        error.ProtocolType => negErrno(.EPROTOTYPE),
        error.PeerFiltered => negErrno(.EPERM),
        error.SocketOperationUnsupported => negErrno(.EOPNOTSUPP),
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
        error.PermissionDenied, error.AccessDenied => negErrno(.EACCES),
        error.InvalidCredentials => negErrno(.EPERM),
        error.DescriptorCycle => negErrno(.ELOOP),
        error.BadFd => negErrno(.EBADF),
        error.TooManyOpenFiles => negErrno(.EMFILE),
        error.OutOfMemory, error.OutOfVirtualSpace, error.ProcessTableFull => negErrno(.ENOMEM),
        error.NoChild => negErrno(.ECHILD),
        error.TooManyArguments, error.StackOverflow => negErrno(.E2BIG),
        error.InvalidElf, error.UnsupportedArch, error.WxViolation, error.SegmentOutOfBounds => negErrno(.ENOEXEC),
        else => negErrno(.EINVAL),
    };
}
