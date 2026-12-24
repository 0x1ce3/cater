//! Linux ABI error numbers. Conversion to a syscall return value is
//! independent of the target register file and has no mutable state.

/// Linux error numbers. Syscall handlers return their negated values.
pub const Errno = enum(u16) {
    EPERM = 1,
    ENOENT = 2,
    ESRCH = 3,
    EINTR = 4,
    EIO = 5,
    /// A filesystem socket cannot be opened as a regular file.
    ENXIO = 6,
    /// An argument vector or an individual string exceeds the exec limit.
    E2BIG = 7,
    ENOEXEC = 8,
    EBADF = 9,
    ECHILD = 10,
    EAGAIN = 11,
    ENOMEM = 12,
    EACCES = 13,
    EFAULT = 14,
    EBUSY = 16,
    EEXIST = 17,
    EXDEV = 18,
    ENODEV = 19,
    ENOTDIR = 20,
    EISDIR = 21,
    EINVAL = 22,
    EMFILE = 24,
    /// The descriptor does not support this terminal operation.
    ENOTTY = 25,
    EFBIG = 27,
    ENOSPC = 28,
    ESPIPE = 29,
    EROFS = 30,
    EPIPE = 32,
    ERANGE = 34,
    /// A blocking record lock would create a wait cycle.
    EDEADLK = 35,
    ENAMETOOLONG = 36,
    /// No space remains for a lock or pending waiter.
    ENOLCK = 37,
    ENOSYS = 38,
    ENOTEMPTY = 39,
    /// A queued descriptor would create a reference cycle.
    ELOOP = 40,
    /// A request would wrap a 64-bit file position.
    EOVERFLOW = 75,
    ENOTSOCK = 88,
    EDESTADDRREQ = 89,
    EMSGSIZE = 90,
    /// A local socket at a pathname has a different transport type.
    EPROTOTYPE = 91,
    ENOPROTOOPT = 92,
    EPROTONOSUPPORT = 93,
    ESOCKTNOSUPPORT = 94,
    EOPNOTSUPP = 95,
    EAFNOSUPPORT = 97,
    EADDRINUSE = 98,
    EADDRNOTAVAIL = 99,
    ENETUNREACH = 101,
    ECONNRESET = 104,
    ENOBUFS = 105,
    EISCONN = 106,
    ENOTCONN = 107,
    ETOOMANYREFS = 109,
    ETIMEDOUT = 110,
    ECONNREFUSED = 111,
    EHOSTUNREACH = 113,
    EALREADY = 114,
    EINPROGRESS = 115,
};

/// Encodes an `Errno` as a negative Linux syscall return value.
pub inline fn negErrno(e: Errno) i64 {
    return -@as(i64, @backingInt(e));
}
