//! Linux and native user calls. The SDK marshals integer arguments only.
//! Target startup assembly owns the syscall register convention and memory boundary.

const abi = @import("cater_abi");
/// Wire constants for the selected guest.
pub const posix = abi.posix;

extern fn _cater_syscall(a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64, nr: u64) callconv(.c) i64;

/// Issue a system call with 0 arguments and preserve signed errors.
pub inline fn syscall0(nr: u64) i64 {
    return _cater_syscall(0, 0, 0, 0, 0, 0, nr);
}

/// Issue a system call with 1 arguments and preserve signed errors.
pub inline fn syscall1(nr: u64, a0: u64) i64 {
    return _cater_syscall(a0, 0, 0, 0, 0, 0, nr);
}

/// Issue a system call with 2 arguments and preserve signed errors.
pub inline fn syscall2(nr: u64, a0: u64, a1: u64) i64 {
    return _cater_syscall(a0, a1, 0, 0, 0, 0, nr);
}

/// Issue a system call with 3 arguments and preserve signed errors.
pub inline fn syscall3(nr: u64, a0: u64, a1: u64, a2: u64) i64 {
    return _cater_syscall(a0, a1, a2, 0, 0, 0, nr);
}

/// Issue a system call with 4 arguments and preserve signed errors.
pub inline fn syscall4(nr: u64, a0: u64, a1: u64, a2: u64, a3: u64) i64 {
    return _cater_syscall(a0, a1, a2, a3, 0, 0, nr);
}

/// Issue a system call with 6 arguments and preserve signed errors.
pub inline fn syscall6(nr: u64, a0: u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) i64 {
    return _cater_syscall(a0, a1, a2, a3, a4, a5, nr);
}

/// Reads or changes descriptor and file status flags, or duplicates a file.
pub fn fcntl(fd: i32, command: u32, arg: u32) i64 {
    return syscall3(posix.Sys.fcntl, @bitCast(@as(i64, fd)), command, arg);
}

/// Create a nonblocking or blocking file event stream.
pub fn inotifyInit1(flags: u32) i64 {
    return syscall1(posix.Sys.inotify_init1, flags);
}

/// Invoke the Linux kernel log control interface. READ operations interpret
/// value as the buffer length. CONSOLE_LEVEL uses it as a threshold.
pub fn klogctl(action: @import("cater_abi").kmsg.Action, buf: ?[*]u8, value: u32) i64 {
    return syscall3(posix.Sys.syslog, @backingInt(action), @intFromPtr(buf), value);
}

/// Watch a path or replace an existing watch on the same inode.
pub fn inotifyAddWatch(fd: i32, path: [*:0]const u8, mask: u32) i64 {
    return syscall3(posix.Sys.inotify_add_watch, @bitCast(@as(i64, fd)), @intFromPtr(path), mask);
}

/// Remove a watch from its original open description.
pub fn inotifyRmWatch(fd: i32, wd: i32) i64 {
    return syscall2(posix.Sys.inotify_rm_watch, @bitCast(@as(i64, fd)), @bitCast(@as(i64, wd)));
}

/// Open a signal descriptor with fd -1, or replace an existing filter.
pub fn signalfd(fd: i32, mask: *const u64, flags: u32) i64 {
    return syscall4(posix.Sys.signalfd4, @bitCast(@as(i64, fd)), @intFromPtr(mask), @sizeOf(u64), flags);
}

/// Queue one signal value to a process or a specific member thread.
pub fn queueSignal(pid: u32, tid: ?u32, sig: u32, value: u64) i64 {
    const info = posix.SigInfo{ .signo = @bitCast(sig), .code = -1, .value = value };
    if (tid) |id| return syscall4(posix.Sys.rt_tgsigqueueinfo, pid, id, sig, @intFromPtr(&info));
    return syscall3(posix.Sys.rt_sigqueueinfo, pid, sig, @intFromPtr(&info));
}

/// Create a shared counter or semaphore.
pub fn eventfd(initial: u32, flags: u32) i64 {
    return syscall2(posix.Sys.eventfd2, initial, flags);
}

/// Query the process's real, virtual or profiling interval timer.
pub fn getitimer(which: u32, current: *posix.ItimerVal) i64 {
    return syscall2(posix.Sys.getitimer, which, @intFromPtr(current));
}

/// Replace an interval timer. A null or zero initial value disarms it.
pub fn setitimer(which: u32, next: ?*const posix.ItimerVal, old: ?*posix.ItimerVal) i64 {
    return syscall3(posix.Sys.setitimer, which, @intFromPtr(next), @intFromPtr(old));
}

/// Schedule SIGALRM and return the previous alarm's remaining whole
/// seconds rounded upward, or a negative errno.
pub fn alarm(seconds: u32) i64 {
    var old: posix.ItimerVal = undefined;
    const rc = setitimer(posix.ITIMER_REAL, &.{ .value = .{ .tv_sec = seconds } }, &old);
    if (rc < 0) return rc;
    return old.value.tv_sec + @as(i64, @intFromBool(old.value.tv_usec != 0));
}

/// Allocate a disarmed process timer. A null event requests SIGALRM.
pub fn timerCreate(clock: u32, event: ?*const posix.SigEvent, id: *u32) i64 {
    return syscall3(posix.Sys.timer_create, clock, @intFromPtr(event), @intFromPtr(id));
}

/// Exchange a relative or absolute POSIX timer schedule.
pub fn timerSettime(id: u32, flags: u32, next: *const posix.ItimerSpec, old: ?*posix.ItimerSpec) i64 {
    return syscall4(posix.Sys.timer_settime, id, flags, @intFromPtr(next), @intFromPtr(old));
}

/// Query the relative time remaining and the repeat interval.
pub fn timerGettime(id: u32, current: *posix.ItimerSpec) i64 {
    return syscall2(posix.Sys.timer_gettime, id, @intFromPtr(current));
}

/// Read the additional expirations in the last delivered signal.
pub fn timerGetoverrun(id: u32) i64 {
    return syscall1(posix.Sys.timer_getoverrun, id);
}

/// Cancel and release a timer owned by the calling process.
pub fn timerDelete(id: u32) i64 {
    return syscall1(posix.Sys.timer_delete, id);
}

/// Open a disarmed timer descriptor.
pub fn timerfdCreate(clock: u32, flags: u32) i64 {
    return syscall2(posix.Sys.timerfd_create, clock, flags);
}

/// Atomically replace the initial expiration and interval.
pub fn timerfdSettime(fd: i32, flags: u32, next: *const posix.ItimerSpec, old: ?*posix.ItimerSpec) i64 {
    return syscall4(posix.Sys.timerfd_settime, @bitCast(@as(i64, fd)), flags, @intFromPtr(next), @intFromPtr(old));
}

/// Query the relative time until the next expiration.
pub fn timerfdGettime(fd: i32, current: *posix.ItimerSpec) i64 {
    return syscall2(posix.Sys.timerfd_gettime, @bitCast(@as(i64, fd)), @intFromPtr(current));
}

/// Open an empty epoll interest set.
pub fn epollCreate1(flags: u32) i64 {
    return syscall1(posix.Sys.epoll_create1, flags);
}

/// Add, replace or remove an interest in an open description.
pub fn epollCtl(set: i32, operation: u32, fd: i32, interest: ?*const posix.EpollEvent) i64 {
    return syscall4(posix.Sys.epoll_ctl, @bitCast(@as(i64, set)), operation, @bitCast(@as(i64, fd)), @intFromPtr(interest));
}

/// Receive ready events. A negative timeout waits indefinitely.
pub fn epollWait(set: i32, output: []posix.EpollEvent, timeout_ms: i32) i64 {
    return epollPwait(set, output, timeout_ms, null);
}

/// Temporarily install a signal mask while waiting for events.
pub fn epollPwait(set: i32, output: []posix.EpollEvent, timeout_ms: i32, mask: ?*const u64) i64 {
    return syscall6(posix.Sys.epoll_pwait, @bitCast(@as(i64, set)), @intFromPtr(output.ptr), output.len, @bitCast(@as(i64, timeout_ms)), @intFromPtr(mask), @sizeOf(u64));
}

/// Wait with a relative timespec and an optional temporary signal mask.
pub fn epollPwait2(set: i32, output: []posix.EpollEvent, timeout: ?*const posix.Timespec, mask: ?*const u64) i64 {
    return syscall6(posix.Sys.epoll_pwait2, @bitCast(@as(i64, set)), @intFromPtr(output.ptr), output.len, @intFromPtr(timeout), @intFromPtr(mask), @sizeOf(u64));
}

/// Wait on Linux read, write and exception sets. Protect the caller's
/// relative timeout from the raw syscall's remaining-time writeback.
pub fn pselect(nfds: usize, read_set: ?*posix.FdSet, write_set: ?*posix.FdSet, except_set: ?*posix.FdSet, timeout: ?*const posix.Timespec, mask: ?*const u64) i64 {
    var remaining = if (timeout) |ts| ts.* else posix.Timespec{};
    const sig = posix.PselectMask{ .address = @intFromPtr(mask) };
    return syscall6(posix.Sys.pselect6, nfds, @intFromPtr(read_set), @intFromPtr(write_set), @intFromPtr(except_set), if (timeout != null) @intFromPtr(&remaining) else 0, if (mask != null) @intFromPtr(&sig) else 0);
}

/// Waits for descriptor readiness. Null means indefinite, zero is a snapshot.
pub fn ppoll(fds: []posix.PollFd, timeout: ?*const posix.Timespec) i64 {
    return ppollMasked(fds, timeout, null);
}

/// Replace the blocked set atomically for the duration of a readiness wait.
pub fn ppollMasked(fds: []posix.PollFd, timeout: ?*const posix.Timespec, mask: ?*const u64) i64 {
    return syscall6(posix.Sys.ppoll, @intFromPtr(fds.ptr), fds.len, @intFromPtr(timeout), @intFromPtr(mask), @sizeOf(u64), 0);
}

/// Millisecond wrapper. A negative timeout waits indefinitely.
pub fn poll(fds: []posix.PollFd, timeout_ms: i32) i64 {
    if (timeout_ms < 0) return ppoll(fds, null);
    const ts = posix.Timespec{ .tv_sec = @divTrunc(timeout_ms, 1000), .tv_nsec = @rem(timeout_ms, 1000) * 1_000_000 };
    return ppoll(fds, &ts);
}

/// Create a connected pair. The kernel publishes both descriptors together.
pub fn socketpair(domain: u32, kind: u32, protocol: u32, fds: *[2]i32) i64 {
    return syscall4(posix.Sys.socketpair, domain, kind, protocol, @intFromPtr(fds));
}

/// Creates a stream or datagram socket. The returned fd uses ordinary close and dup.
pub fn socket(domain: u32, kind: u32, protocol: u32) i64 {
    return syscall3(posix.Sys.socket, domain, kind, protocol);
}

/// Binds an IPv4 socket. A zero port selects an ephemeral port.
pub fn bind(fd: i32, local: *const posix.SockAddrIn) i64 {
    return syscall3(posix.Sys.bind, @bitCast(@as(i64, fd)), @intFromPtr(local), @sizeOf(posix.SockAddrIn));
}

/// Bind an IPv6 address and scope. Port zero requests an ephemeral port.
pub fn bind6(fd: i32, local: *const posix.SockAddrIn6) i64 {
    return syscall3(posix.Sys.bind, @bitCast(@as(i64, fd)), @intFromPtr(local), @sizeOf(posix.SockAddrIn6));
}

/// Return the IPv6 local address and scope.
pub fn getsockname6(fd: i32, local: *posix.SockAddrIn6) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn6);
    return syscall3(posix.Sys.getsockname, @bitCast(@as(i64, fd)), @intFromPtr(local), @intFromPtr(&len));
}

/// Read the connected IPv6 destination.
pub fn getpeername6(fd: i32, peer: *posix.SockAddrIn6) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn6);
    return syscall3(posix.Sys.getpeername, @bitCast(@as(i64, fd)), @intFromPtr(peer), @intFromPtr(&len));
}

/// Send a packet to an IPv6 peer or the default destination.
pub fn sendto6(fd: i32, bytes: []const u8, flags: u32, peer: ?*const posix.SockAddrIn6) i64 {
    return syscall6(posix.Sys.sendto, @bitCast(@as(i64, fd)), @intFromPtr(bytes.ptr), bytes.len, flags, @intFromPtr(peer), if (peer == null) 0 else @sizeOf(posix.SockAddrIn6));
}

/// Receive a packet and optionally its IPv6 source and scope.
pub fn recvfrom6(fd: i32, bytes: []u8, flags: u32, source: ?*posix.SockAddrIn6) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn6);
    return syscall6(posix.Sys.recvfrom, @bitCast(@as(i64, fd)), @intFromPtr(bytes.ptr), bytes.len, flags, @intFromPtr(source), if (source == null) 0 else @intFromPtr(&len));
}

/// Set an IPv6 peer, preserving any explicit interface scope.
pub fn connect6(fd: i32, peer: *const posix.SockAddrIn6) i64 {
    return syscall3(posix.Sys.connect, @bitCast(@as(i64, fd)), @intFromPtr(peer), @sizeOf(posix.SockAddrIn6));
}

/// Enable passive TCP or local connections with a bounded queue.
pub fn listen(fd: i32, backlog: u32) i64 {
    return syscall2(posix.Sys.listen, @bitCast(@as(i64, fd)), backlog);
}

/// Receive an IPv6 TCP connection and optionally copy its full peer name.
pub fn accept6(fd: i32, peer: ?*posix.SockAddrIn6, flags: u32) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn6);
    return syscall4(posix.Sys.accept4, @bitCast(@as(i64, fd)), @intFromPtr(peer), if (peer == null) 0 else @intFromPtr(&len), flags);
}

/// Receives the next TCP connection and optionally copies the peer address.
pub fn accept(fd: i32, peer: ?*posix.SockAddrIn) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn);
    return syscall3(posix.Sys.accept, @bitCast(@as(i64, fd)), @intFromPtr(peer), if (peer == null) 0 else @intFromPtr(&len));
}

/// Accepts a TCP connection with optional SOCK_CLOEXEC and SOCK_NONBLOCK.
pub fn accept4(fd: i32, peer: ?*posix.SockAddrIn, flags: u32) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn);
    return syscall4(posix.Sys.accept4, @bitCast(@as(i64, fd)), @intFromPtr(peer), if (peer == null) 0 else @intFromPtr(&len), flags);
}

/// Returns the local IPv4 endpoint, including an automatically assigned port.
pub fn getsockname(fd: i32, local: *posix.SockAddrIn) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn);
    return syscall3(posix.Sys.getsockname, @bitCast(@as(i64, fd)), @intFromPtr(local), @intFromPtr(&len));
}

/// Returns the remote IPv4 endpoint of a connected socket.
pub fn getpeername(fd: i32, peer: *posix.SockAddrIn) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn);
    return syscall3(posix.Sys.getpeername, @bitCast(@as(i64, fd)), @intFromPtr(peer), @intFromPtr(&len));
}

/// Sets a binary socket option.
pub fn setsockopt(fd: i32, level: u32, name: u32, value: []const u8) i64 {
    return syscall6(posix.Sys.setsockopt, @bitCast(@as(i64, fd)), level, name, @intFromPtr(value.ptr), value.len, 0);
}

/// Reads a binary socket option with a caller-provided capacity.
pub fn getsockopt(fd: i32, level: u32, name: u32, value: []u8, len: *u32) i64 {
    if (len.* > value.len) return posix.negErrno(.EINVAL);
    return syscall6(posix.Sys.getsockopt, @bitCast(@as(i64, fd)), level, name, @intFromPtr(value.ptr), @intFromPtr(len), 0);
}

/// Configures the receive deadline shared by all aliases of this socket.
pub fn setReceiveTimeout(fd: i32, us: u64) i64 {
    const timeout = posix.Timeval.fromMicros(us);
    return setsockopt(fd, posix.SOL_SOCKET, posix.SO_RCVTIMEO, @import("std").mem.asBytes(&timeout));
}

/// Gather all vectors into one UDP datagram or write a file or stream.
pub fn writev(fd: i32, vectors: []const posix.IoVec) i64 {
    return syscall3(posix.Sys.writev, @bitCast(@as(i64, fd)), @intFromPtr(vectors.ptr), vectors.len);
}

/// Scatter input across multiple writable ranges.
pub fn readv(fd: i32, vectors: []const posix.IoVec) i64 {
    return syscall3(posix.Sys.readv, @bitCast(@as(i64, fd)), @intFromPtr(vectors.ptr), vectors.len);
}

/// Send to a connected peer with per-operation flags.
pub fn send(fd: i32, bytes: []const u8, flags: u32) i64 {
    return sendto(fd, bytes, flags, null);
}

/// Receive from a connected peer without requesting an address.
pub fn recv(fd: i32, bytes: []u8, flags: u32) i64 {
    return recvfrom(fd, bytes, flags, null);
}

/// Gather a stream prefix or a single addressed UDP packet.
pub fn sendmsg(fd: i32, message: *const posix.MsgHdr, flags: u32) i64 {
    return syscall3(posix.Sys.sendmsg, @bitCast(@as(i64, fd)), @intFromPtr(message), flags);
}

/// Scatter a stream prefix or a UDP packet. Only UDP reports MSG_TRUNC.
pub fn recvmsg(fd: i32, message: *posix.MsgHdr, flags: u32) i64 {
    return syscall3(posix.Sys.recvmsg, @bitCast(@as(i64, fd)), @intFromPtr(message), flags);
}

/// Send a batch. Check the final stream byte count before retrying.
pub fn sendmmsg(fd: i32, messages: []posix.MMsgHdr, flags: u32) i64 {
    return syscall4(posix.Sys.sendmmsg, @bitCast(@as(i64, fd)), @intFromPtr(messages.ptr), messages.len, flags);
}

/// Receive several messages against one relative timeout.
pub fn recvmmsg(fd: i32, messages: []posix.MMsgHdr, flags: u32, timeout: ?*const posix.Timespec) i64 {
    return syscall6(posix.Sys.recvmmsg, @bitCast(@as(i64, fd)), @intFromPtr(messages.ptr), messages.len, flags, @intFromPtr(timeout), 0);
}

/// Send UDP to an optional peer or TCP with a null destination.
pub fn sendto(fd: i32, bytes: []const u8, flags: u32, peer: ?*const posix.SockAddrIn) i64 {
    return syscall6(posix.Sys.sendto, @bitCast(@as(i64, fd)), @intFromPtr(bytes.ptr), bytes.len, flags, @intFromPtr(peer), if (peer == null) 0 else @sizeOf(posix.SockAddrIn));
}

/// Receive bytes and optionally copy the UDP source address.
pub fn recvfrom(fd: i32, bytes: []u8, flags: u32, source: ?*posix.SockAddrIn) i64 {
    var len: u32 = @sizeOf(posix.SockAddrIn);
    return syscall6(posix.Sys.recvfrom, @bitCast(@as(i64, fd)), @intFromPtr(bytes.ptr), bytes.len, flags, @intFromPtr(source), if (source == null) 0 else @intFromPtr(&len));
}

/// Disconnect a datagram peer while keeping the local binding.
pub fn disconnect(fd: i32) i64 {
    const family: u16 = posix.AF_UNSPEC;
    return syscall3(posix.Sys.connect, @bitCast(@as(i64, fd)), @intFromPtr(&family), @sizeOf(u16));
}

/// Starts a TCP connection or selects the default UDP peer.
pub fn connect(fd: i32, peer: *const posix.SockAddrIn) i64 {
    return syscall3(posix.Sys.connect, @bitCast(@as(i64, fd)), @intFromPtr(peer), @sizeOf(posix.SockAddrIn));
}

/// Shuts down one or both directions across all aliases of a socket.
pub fn shutdown(fd: i32, how: u32) i64 {
    return syscall2(posix.Sys.shutdown, @bitCast(@as(i64, fd)), how);
}

/// Request entropy. A positive result can be shorter than the supplied slice.
pub fn getrandom(buf: []u8, flags: u32) i64 {
    return syscall3(posix.Sys.getrandom, @intFromPtr(buf.ptr), buf.len, flags);
}

/// Reads up to `buf.len` bytes from file descriptor `fd`.
pub fn read(fd: i32, buf: []u8) i64 {
    return syscall3(posix.Sys.read, @bitCast(@as(i64, fd)), @intFromPtr(buf.ptr), buf.len);
}

/// Raw-address variant of `read` (used to test `-EFAULT` on invalid/RO user pointers).
pub fn readRaw(fd: i32, buf_addr: u64, len: usize) i64 {
    return syscall3(posix.Sys.read, @bitCast(@as(i64, fd)), buf_addr, len);
}

/// Writes `data` to file descriptor `fd`.
pub fn write(fd: i32, data: []const u8) i64 {
    return syscall3(posix.Sys.write, @bitCast(@as(i64, fd)), @intFromPtr(data.ptr), data.len);
}

/// Raw-address variant of `write` (used to test `-EFAULT` on kernel/invalid pointers).
pub fn writeRaw(fd: i32, buf_addr: u64, len: usize) i64 {
    return syscall3(posix.Sys.write, @bitCast(@as(i64, fd)), buf_addr, len);
}

/// Opens `path` relative to `AT_FDCWD` with POSIX `flags` and `mode`.
pub fn open(path: [*:0]const u8, flags: u32, mode: u32) i64 {
    return openat(posix.AT_FDCWD, path, flags, mode);
}

/// Like `open`, resolving relative paths from `dir` or `AT_FDCWD`.
pub fn openat(dir: i32, path: [*:0]const u8, flags: u32, mode: u32) i64 {
    return syscall4(posix.Sys.openat, @bitCast(@as(i64, dir)), @intFromPtr(path), flags, mode);
}

/// Closes file descriptor `fd`.
pub fn close(fd: i32) i64 {
    return syscall1(posix.Sys.close, @bitCast(@as(i64, fd)));
}

fn positionedVector(nr: u64, fd: i32, vectors: []const posix.IoVec, offset: i64, flags: u32) i64 {
    const raw: u64 = @bitCast(offset);
    return syscall6(nr, @bitCast(@as(i64, fd)), @intFromPtr(vectors.ptr), vectors.len, raw, raw >> 32, flags);
}

/// Read into multiple buffers without advancing the descriptor.
pub fn preadv(fd: i32, vectors: []const posix.IoVec, offset: i64) i64 {
    return positionedVector(posix.Sys.preadv, fd, vectors, offset, 0);
}

/// Write multiple buffers without advancing the descriptor.
pub fn pwritev(fd: i32, vectors: []const posix.IoVec, offset: i64) i64 {
    return positionedVector(posix.Sys.pwritev, fd, vectors, offset, 0);
}

/// Read a vector using -1 for the current cursor or an explicit position.
pub fn preadv2(fd: i32, vectors: []const posix.IoVec, offset: i64, flags: u32) i64 {
    return positionedVector(posix.Sys.preadv2, fd, vectors, offset, flags);
}

/// Override append for a single vector write. An offset of -1 advances the cursor.
pub fn pwritev2(fd: i32, vectors: []const posix.IoVec, offset: i64, flags: u32) i64 {
    return positionedVector(posix.Sys.pwritev2, fd, vectors, offset, flags);
}

/// Read at a byte position while preserving the descriptor's current offset.
pub fn pread(fd: i32, buf: []u8, offset: u64) i64 {
    return syscall4(posix.Sys.pread64, @bitCast(@as(i64, fd)), @intFromPtr(buf.ptr), buf.len, offset);
}

/// Write at a byte position while preserving the descriptor's current offset.
pub fn pwrite(fd: i32, buf: []const u8, offset: u64) i64 {
    return syscall4(posix.Sys.pwrite64, @bitCast(@as(i64, fd)), @intFromPtr(buf.ptr), buf.len, offset);
}

/// Repositions file offset on seekable descriptor `fd`.
pub fn lseek(fd: i32, offset: i64, whence: u32) i64 {
    return syscall3(posix.Sys.lseek, @bitCast(@as(i64, fd)), @bitCast(offset), whence);
}

/// Duplicates `old_fd` onto the lowest free descriptor.
pub fn dup(old_fd: i32) i64 {
    return syscall1(posix.Sys.dup, @bitCast(@as(i64, old_fd)));
}

/// Duplicates `old_fd` onto exact descriptor `new_fd`.
pub fn dup3(old_fd: i32, new_fd: i32, flags: u32) i64 {
    return syscall3(posix.Sys.dup3, @bitCast(@as(i64, old_fd)), @bitCast(@as(i64, new_fd)), flags);
}

/// Creates a POSIX anonymous pipe storing `[read_fd, write_fd]` into `fds`.
pub fn pipe2(fds: *[2]i32, flags: u32) i64 {
    return syscall2(posix.Sys.pipe2, @intFromPtr(fds), flags);
}

/// Reads Linux `dirent64` directory entries from open directory `fd` into `buf`.
pub fn getdents64(fd: i32, buf: []u8) i64 {
    return syscall3(posix.Sys.getdents64, @bitCast(@as(i64, fd)), @intFromPtr(buf.ptr), buf.len);
}

/// Queries metadata for open descriptor `fd`.
pub fn fstat(fd: i32, st: *posix.Stat) i64 {
    return syscall2(posix.Sys.fstat, @bitCast(@as(i64, fd)), @intFromPtr(st));
}

/// Queries metadata for `path` relative to `AT_FDCWD`.
pub fn stat(path: [*:0]const u8, st: *posix.Stat) i64 {
    return fstatat(posix.AT_FDCWD, path, st, 0);
}

/// Like `stat`, resolving relative paths from `dir` or `AT_FDCWD`.
pub fn fstatat(dir: i32, path: [*:0]const u8, st: *posix.Stat, flags: u32) i64 {
    return syscall4(posix.Sys.fstatat, @bitCast(@as(i64, dir)), @intFromPtr(path), @intFromPtr(st), flags);
}

/// Read Linux extended metadata. A null path with AT_EMPTY_PATH queries dir.
pub fn statx(dir: i32, path: ?[*:0]const u8, flags: u32, mask: u32, out: *posix.Statx) i64 {
    return syscall6(posix.Sys.statx, @bitCast(@as(i64, dir)), @intFromPtr(path), flags, mask, @intFromPtr(out), 0);
}

/// Set access and modification stamps. A null pair selects the current time.
pub fn utimensat(dir: i32, path: ?[*:0]const u8, stamps: ?*const [2]posix.Timespec, flags: u32) i64 {
    return syscall4(posix.Sys.utimensat, @bitCast(@as(i64, dir)), @intFromPtr(path), @intFromPtr(stamps), flags);
}

/// Apply a timestamp pair to the retained file even after a rename.
pub fn futimens(fd: i32, stamps: ?*const [2]posix.Timespec) i64 {
    return utimensat(fd, null, stamps, 0);
}

/// Creates directory `path` relative to `AT_FDCWD`.
pub fn mkdir(path: [*:0]const u8, mode: u32) i64 {
    return mkdirat(posix.AT_FDCWD, path, mode);
}

/// Like `mkdir`, resolving relative paths from `dir` or `AT_FDCWD`.
pub fn mkdirat(dir: i32, path: [*:0]const u8, mode: u32) i64 {
    return syscall3(posix.Sys.mkdirat, @bitCast(@as(i64, dir)), @intFromPtr(path), mode);
}

/// Unlinks file (or empty directory when `flags == AT_REMOVEDIR`) at `path`.
pub fn unlink(path: [*:0]const u8, flags: u32) i64 {
    return unlinkat(posix.AT_FDCWD, path, flags);
}

/// Like `unlink`, resolving relative paths from `dir` or `AT_FDCWD`.
pub fn unlinkat(dir: i32, path: [*:0]const u8, flags: u32) i64 {
    return syscall3(posix.Sys.unlinkat, @bitCast(@as(i64, dir)), @intFromPtr(path), flags);
}

/// Sets the working directory from an open directory descriptor.
pub fn fchdir(dir: i32) i64 {
    return syscall1(posix.Sys.fchdir, @bitCast(@as(i64, dir)));
}

/// Add a second name for an existing file relative to two directory handles.
pub fn linkat(src: i32, old: [*:0]const u8, dest: i32, name: [*:0]const u8, flags: u32) i64 {
    return syscall6(posix.Sys.linkat, @bitCast(@as(i64, src)), @intFromPtr(old), @bitCast(@as(i64, dest)), @intFromPtr(name), flags, 0);
}

/// Create a symbolic link with an uninterpreted target.
pub fn symlinkat(target: [*:0]const u8, dir: i32, name: [*:0]const u8) i64 {
    return syscall3(posix.Sys.symlinkat, @intFromPtr(target), @bitCast(@as(i64, dir)), @intFromPtr(name));
}

/// Change the mode through an open file.
pub fn fchmod(fd: i32, mode: u32) i64 {
    return syscall2(posix.Sys.fchmod, @bitCast(@as(i64, fd)), mode);
}

/// Change an inode's mode relative to a directory, optionally without following links.
pub fn fchmodat(dir: i32, name: [*:0]const u8, mode: u32, flags: u32) i64 {
    return syscall4(posix.Sys.fchmodat2, @bitCast(@as(i64, dir)), @intFromPtr(name), mode, flags);
}

/// Check owner access without opening a descriptor.
pub fn faccessat(dir: i32, name: [*:0]const u8, mask: u32, flags: u32) i64 {
    return syscall4(posix.Sys.faccessat2, @bitCast(@as(i64, dir)), @intFromPtr(name), mask, flags);
}

/// Read up to buf.len bytes from a link without appending a NUL.
pub fn readlinkat(dir: i32, path: [*:0]const u8, buf: []u8) i64 {
    return syscall4(posix.Sys.readlinkat, @bitCast(@as(i64, dir)), @intFromPtr(path), @intFromPtr(buf.ptr), buf.len);
}

/// Copies the process's current working directory into `buf`.
pub fn getcwd(buf: []u8) i64 {
    return syscall2(posix.Sys.getcwd, @intFromPtr(buf.ptr), buf.len);
}

/// Changes the process's current working directory to `path`.
pub fn chdir(path: [*:0]const u8) i64 {
    return syscall1(posix.Sys.chdir, @intFromPtr(path));
}

/// Returns the calling process ID.
pub fn getpid() i64 {
    return syscall0(posix.Sys.getpid);
}

/// Returns the calling process's parent PID.
pub fn getppid() i64 {
    return syscall0(posix.Sys.getppid);
}

/// Return the Linux thread ID of the caller.
pub fn gettid() i64 {
    return syscall0(posix.Sys.gettid);
}

/// Query the caller's logical CPU number.
pub fn getcpu(cpu: *u32) i64 {
    return syscall3(posix.Sys.getcpu, @intFromPtr(cpu), 0, 0);
}

/// Read a Linux nice value separately from the syscall status.
pub fn getPriority(which: u32, who: u32, nice: *i32) i64 {
    const raw = syscall2(posix.Sys.getpriority, which, who);
    if (raw < 0) return raw;
    nice.* = 20 - @as(i32, @intCast(raw));
    return 0;
}

/// Set an absolute nice value for a TID, process group or UID.
pub fn setPriority(which: u32, who: u32, nice: i32) i64 {
    return syscall3(posix.Sys.setpriority, which, who, @bitCast(@as(i64, nice)));
}

/// Query the class and legacy reset flag of one TID.
pub fn schedGetScheduler(tid: u32) i64 {
    return syscall1(posix.Sys.sched_getscheduler, tid);
}

/// Change a task's class and static priority together.
pub fn schedSetScheduler(tid: u32, policy: u32, param: *const posix.SchedParam) i64 {
    return syscall3(posix.Sys.sched_setscheduler, tid, policy, @intFromPtr(param));
}

/// Query the static scheduling priority.
pub fn schedGetParam(tid: u32, param: *posix.SchedParam) i64 {
    return syscall2(posix.Sys.sched_getparam, tid, @intFromPtr(param));
}

/// Change the static priority while preserving the scheduling class.
pub fn schedSetParam(tid: u32, param: *const posix.SchedParam) i64 {
    return syscall2(posix.Sys.sched_setparam, tid, @intFromPtr(param));
}

/// Lowest static priority in a Linux policy.
pub fn schedPriorityMin(policy: u32) i64 {
    return syscall1(posix.Sys.sched_get_priority_min, policy);
}

/// Highest static priority in a Linux policy.
pub fn schedPriorityMax(policy: u32) i64 {
    return syscall1(posix.Sys.sched_get_priority_max, policy);
}

/// Query the scheduler quantum of a live TID.
pub fn schedInterval(tid: u32, interval: *posix.Timespec) i64 {
    return syscall2(posix.Sys.sched_rr_get_interval, tid, @intFromPtr(interval));
}

/// Query the extended Linux scheduler record.
pub fn schedGetAttr(tid: u32, attr: *posix.SchedAttr) i64 {
    return syscall4(posix.Sys.sched_getattr, tid, @intFromPtr(attr), @sizeOf(posix.SchedAttr), 0);
}

/// Set a complete record without exposing bytes beyond the supplied value.
pub fn schedSetAttr(tid: u32, attr: posix.SchedAttr) i64 {
    var record = attr;
    record.size = @sizeOf(posix.SchedAttr);
    return syscall3(posix.Sys.sched_setattr, tid, @intFromPtr(&record), 0);
}

/// Restrict one thread to an allowed set. TID zero selects the caller.
pub fn setAffinity(tid: u32, mask: u64) i64 {
    return syscall3(posix.Sys.sched_setaffinity, tid, @sizeOf(u64), @intFromPtr(&mask));
}

/// Look up the scheduler's CPU mask for a TID, or zero for the caller.
pub fn getAffinity(tid: u32, mask: *u64) i64 {
    return syscall3(posix.Sys.sched_getaffinity, tid, @sizeOf(u64), @intFromPtr(mask));
}

/// Compare a process-local word and sleep for at most the relative timeout.
pub fn futexWait(word: *const u32, expected: u32, timeout: ?*const posix.Timespec) i64 {
    return syscall6(posix.Sys.futex, @intFromPtr(word), posix.Futex.wait | posix.Futex.private, expected, @intFromPtr(timeout), 0, 0);
}

/// Return the index of a woken word or a negative errno. A supplied
/// timeout is an absolute reading of CLOCK_MONOTONIC or CLOCK_REALTIME.
pub fn futexWaitVector(list: []const posix.FutexWait, timeout: ?*const posix.Timespec, clock: u32) i64 {
    return syscall6(posix.Sys.futex_waitv, @intFromPtr(list.ptr), list.len, 0, @intFromPtr(timeout), clock, 0);
}

/// Notify a bounded number of process-local waiters.
pub fn futexWake(word: *const u32, count: u32) i64 {
    return syscall6(posix.Sys.futex, @intFromPtr(word), posix.Futex.wake | posix.Futex.private, count, 0, 0, 0);
}

/// Atomically update a private word and conditionally wake its queue.
pub fn futexWakeOp(word: *const u32, wake: u32, next: *u32, limit: u32, encoded: u32) i64 {
    return syscall6(posix.Sys.futex, @intFromPtr(word), posix.Futex.wake_op | posix.Futex.private, wake, limit, @intFromPtr(next), encoded);
}

/// Atomically check the source word, wake a prefix and move additional waiters.
pub fn futexRequeue(word: *const u32, expected: u32, wake: u32, next: *const u32, count: u32) i64 {
    return syscall6(posix.Sys.futex, @intFromPtr(word), posix.Futex.cmp_requeue | posix.Futex.private, wake, count, @intFromPtr(next), expected);
}

/// Query the real user ID.
pub fn getuid() i64 {
    return syscall0(posix.Sys.getuid);
}

/// Query the effective user ID.
pub fn geteuid() i64 {
    return syscall0(posix.Sys.geteuid);
}

/// Query the real group ID.
pub fn getgid() i64 {
    return syscall0(posix.Sys.getgid);
}

/// Query the effective group ID.
pub fn getegid() i64 {
    return syscall0(posix.Sys.getegid);
}

/// Populates kernel identification strings in `uts`.
pub fn uname(uts: *posix.UtsName) i64 {
    return syscall1(posix.Sys.uname, @intFromPtr(uts));
}

/// Read Unix time in seconds and microseconds.
pub fn gettimeofday(tv: *posix.Timeval) i64 {
    return syscall2(posix.Sys.gettimeofday, @intFromPtr(tv), 0);
}

/// Read UTC directly from an open hardware clock.
pub fn rtcReadTime(fd: i32, value: *posix.RtcTime) i64 {
    return ioctl(fd, posix.RTC_RD_TIME, @intFromPtr(value));
}

/// Read real, elapsed or CPU time in seconds and nanoseconds.
pub fn clockGettime(clk_id: u32, ts: *posix.Timespec) i64 {
    return syscall2(posix.Sys.clock_gettime, clk_id, @intFromPtr(ts));
}

/// Wait for a real, elapsed or CPU clock deadline. Relative waits can report
/// the unslept time if interrupted by a signal.
pub fn clockNanosleep(clock: u32, flags: u32, req: *const posix.Timespec, remaining: ?*posix.Timespec) i64 {
    return syscall4(posix.Sys.clock_nanosleep, clock, flags, @intFromPtr(req), @intFromPtr(remaining));
}

/// Query the resolution of a real, elapsed or CPU clock.
pub fn clockGetres(clk_id: u32, ts: ?*posix.Timespec) i64 {
    return syscall2(posix.Sys.clock_getres, clk_id, @intFromPtr(ts));
}

/// Query a process resource ceiling.
pub fn getrlimit(resource: u32, out: *posix.Rlimit) i64 {
    return syscall2(posix.Sys.getrlimit, resource, @intFromPtr(out));
}

/// Apply a new pair to all threads of this process.
pub fn setrlimit(resource: u32, next: *const posix.Rlimit) i64 {
    return syscall2(posix.Sys.setrlimit, resource, @intFromPtr(next));
}

/// Query or exchange limits for this process or a direct child.
pub fn prlimit(pid: i32, resource: u32, next: ?*const posix.Rlimit, old: ?*posix.Rlimit) i64 {
    return syscall4(posix.Sys.prlimit64, @bitCast(@as(i64, pid)), resource, @intFromPtr(next), @intFromPtr(old));
}

/// Read thread, process or collected child usage.
pub fn getrusage(which: i32, record: *posix.Rusage) i64 {
    return syscall2(posix.Sys.getrusage, @bitCast(@as(i64, which)), @intFromPtr(record));
}

/// Return elapsed user clock ticks and optionally copy process ticks.
pub fn times(record: ?*posix.Tms) i64 {
    return syscall1(posix.Sys.times, @intFromPtr(record));
}

/// Sleeps for the duration specified by `req`.
pub fn nanosleep(req: *const posix.Timespec) i64 {
    return syscall2(posix.Sys.nanosleep, @intFromPtr(req), 0);
}

/// Voluntarily yields the CPU.
pub fn schedYield() i64 {
    return syscall0(posix.Sys.sched_yield);
}

/// Queries or adjusts the process heap break (`0` queries current break).
pub fn brk(addr: u64) u64 {
    return @bitCast(syscall1(posix.Sys.brk, addr));
}

/// Maps anonymous or file-backed memory into the process's address space.
pub fn mmap(addr_hint: u64, length: usize, prot: u32, flags: u32, fd: i32, offset: u64) i64 {
    return syscall6(
        posix.Sys.mmap,
        addr_hint,
        length,
        prot,
        flags,
        @bitCast(@as(i64, fd)),
        offset,
    );
}

/// Rename a file or directory relative to the current working directory.
pub fn rename(old: [*:0]const u8, new: [*:0]const u8) i64 {
    return renameat2(posix.AT_FDCWD, old, posix.AT_FDCWD, new, 0);
}

/// Rename with optional RENAME_NOREPLACE. Each path has its own directory base.
pub fn renameat2(old_dir: i32, old: [*:0]const u8, new_dir: i32, new: [*:0]const u8, flags: u32) i64 {
    return syscall6(posix.Sys.renameat2, @bitCast(@as(i64, old_dir)), @intFromPtr(old), @bitCast(@as(i64, new_dir)), @intFromPtr(new), flags, 0);
}

/// Flush a file or directory and its device cache.
pub fn fsync(fd: i32) i64 {
    return syscall1(posix.Sys.fsync, @bitCast(@as(i64, fd)));
}

/// Flush file data with all metadata needed to recover the bytes.
pub fn fdatasync(fd: i32) i64 {
    return syscall1(posix.Sys.fdatasync, @bitCast(@as(i64, fd)));
}

/// Synchronously write a mapped range back to its file with MS_SYNC.
pub fn msync(addr: u64, length: usize, flags: u32) i64 {
    return syscall3(posix.Sys.msync, addr, length, flags);
}

/// Resize an existing file by name, zero-filling any extension.
pub fn truncate(path: [*:0]const u8, size: i64) i64 {
    return syscall2(posix.Sys.truncate, @intFromPtr(path), @bitCast(size));
}

/// Resize a writable file without changing its current offset.
pub fn ftruncate(fd: i32, size: i64) i64 {
    return syscall2(posix.Sys.ftruncate, @bitCast(@as(i64, fd)), @bitCast(size));
}

/// Return one residency byte per 4 KiB page, without populating the view.
pub fn mincore(addr: u64, length: usize, vector: []u8) i64 {
    if (length == 0 or vector.len <= (length - 1) / 4096) return posix.negErrno(.EINVAL);
    return syscall3(posix.Sys.mincore, addr, length, @intFromPtr(vector.ptr));
}

/// Change access to a page-aligned private range under W^X.
pub fn mprotect(address: u64, length: usize, prot: u32) i64 {
    return syscall3(posix.Sys.mprotect, address, length, prot);
}

/// Unmaps a virtual memory range previously mapped by `mmap`.
pub fn munmap(addr: u64, length: usize) i64 {
    return syscall2(posix.Sys.munmap, addr, length);
}

/// Exchange a machine word or a pointer with an open device.
pub fn ioctl(fd: i32, request: u32, arg: usize) i64 {
    return syscall3(posix.Sys.ioctl, @bitCast(@as(i64, fd)), request, arg);
}

/// Read the terminal modes and control character bindings.
pub fn tcgetattr(fd: i32, modes: *posix.tty.Termios) i64 {
    return ioctl(fd, posix.tty.TCGETS, @intFromPtr(modes));
}

/// Set terminal modes with TCSETS, TCSETSW or TCSETSF.
pub fn tcsetattr(fd: i32, request: u32, modes: *const posix.tty.Termios) i64 {
    if (request != posix.tty.TCSETS and request != posix.tty.TCSETSW and request != posix.tty.TCSETSF)
        return posix.negErrno(.EINVAL);
    return ioctl(fd, request, @intFromPtr(modes));
}

/// Return the controlling terminal's foreground group or negative errno.
pub fn tcgetpgrp(fd: i32) i64 {
    var pgid: u32 = 0;
    const rc = ioctl(fd, posix.tty.TIOCGPGRP, @intFromPtr(&pgid));
    return if (rc < 0) rc else pgid;
}

/// Hand the terminal to a group in this session.
pub fn tcsetpgrp(fd: i32, pgid: u32) i64 {
    return ioctl(fd, posix.tty.TIOCSPGRP, @intFromPtr(&pgid));
}

/// Return the session controlling this terminal or negative errno.
pub fn tcgetsid(fd: i32) i64 {
    var sid: u32 = 0;
    const rc = ioctl(fd, posix.tty.TIOCGSID, @intFromPtr(&sid));
    return if (rc < 0) rc else sid;
}

/// Read the terminal size of an open console.
pub fn windowSize(fd: i32, size: *posix.Winsize) i64 {
    return ioctl(fd, posix.TIOCGWINSZ, @intFromPtr(size));
}

/// Copy from a regular file. A supplied offset leaves the input cursor unchanged.
pub fn sendfile(out: i32, in: i32, offset: ?*i64, count: usize) i64 {
    return syscall4(posix.Sys.sendfile, @bitCast(@as(i64, out)), @bitCast(@as(i64, in)), @intFromPtr(offset), count);
}

/// Copy a regular-file range. Null positions use the shared cursors.
pub fn copyFileRange(in: i32, src: ?*i64, out: i32, dst: ?*i64, count: usize, flags: u32) i64 {
    return syscall6(posix.Sys.copy_file_range, @bitCast(@as(i64, in)), @intFromPtr(src), @bitCast(@as(i64, out)), @intFromPtr(dst), count, flags);
}

/// Transfer a range through a pipe. A pipe offset must be null.
pub fn splice(in: i32, src: ?*i64, out: i32, dst: ?*i64, count: usize, flags: u32) i64 {
    return syscall6(posix.Sys.splice, @bitCast(@as(i64, in)), @intFromPtr(src), @bitCast(@as(i64, out)), @intFromPtr(dst), count, flags);
}

/// Duplicate input into a different pipe while leaving the input readable.
pub fn tee(in: i32, out: i32, count: usize, flags: u32) i64 {
    return syscall4(posix.Sys.tee, @bitCast(@as(i64, in)), @bitCast(@as(i64, out)), count, flags);
}

/// Submit or receive vectors through the specified pipe end.
pub fn vmsplice(fd: i32, vectors: []const posix.IoVec, flags: u32) i64 {
    return syscall4(posix.Sys.vmsplice, @bitCast(@as(i64, fd)), @intFromPtr(vectors.ptr), vectors.len, flags);
}

/// Query or resize the buffer shared by both pipe ends.
pub fn pipeCapacity(fd: i32, bytes: ?u32) i64 {
    return fcntl(fd, if (bytes == null) posix.F_GETPIPE_SZ else posix.F_SETPIPE_SZ, bytes orelse 0);
}

/// Return the current queued byte count using FIONREAD.
pub fn bytesAvailable(fd: i32, result: *i32) i64 {
    return ioctl(fd, posix.tty.FIONREAD, @intFromPtr(result));
}

/// Exchange the permission mask applied to new files and directories.
pub fn umask(mask: u32) i64 {
    return syscall1(posix.Sys.umask, mask);
}

/// Query or change the calling thread's blocked signals.
pub fn sigprocmask(how: u32, set: ?*const u64, old: ?*u64) i64 {
    return syscall4(posix.Sys.rt_sigprocmask, how, @intFromPtr(set), @intFromPtr(old), @sizeOf(u64));
}

/// Query a process group. Zero selects the current process.
pub fn getpgid(pid: u32) i64 {
    return syscall1(posix.Sys.getpgid, pid);
}

/// Query the caller's session or the session of a specific process.
pub fn getsid(pid: u32) i64 {
    return syscall1(posix.Sys.getsid, pid);
}

/// Create a new session with the caller as its leader.
pub fn setsid() i64 {
    return syscall0(posix.Sys.setsid);
}

/// Move a process into a job. Group zero uses the target's own PID.
pub fn setpgid(pid: u32, pgid: u32) i64 {
    return syscall2(posix.Sys.setpgid, pid, pgid);
}

/// Signal a process group. Zero selects the caller's group. Linux reserves
/// -1 for broadcast, so an explicit group one is not representable.
pub fn killpg(pgid: u32, sig: u32) i64 {
    if (pgid == 1 or pgid > 0x7fff_ffff) return posix.negErrno(.EINVAL);
    return syscall2(posix.Sys.kill, @bitCast(-@as(i64, pgid)), sig);
}

/// Send a signal to a PID, or use signal zero to check its existence.
pub fn kill(pid: u32, sig: u32) i64 {
    return syscall2(posix.Sys.kill, pid, sig);
}

/// Install or query a Linux signal disposition.
pub fn sigaction(sig: u32, action: ?*const posix.SigAction, old: ?*posix.SigAction) i64 {
    return syscall4(posix.Sys.rt_sigaction, sig, @intFromPtr(action), @intFromPtr(old), @sizeOf(u64));
}

/// Query pending blocked signals.
pub fn sigpending(set: *u64) i64 {
    return syscall2(posix.Sys.rt_sigpending, @intFromPtr(set), @sizeOf(u64));
}

/// Atomically install a mask and wait for delivery.
pub fn sigsuspend(mask: *const u64) i64 {
    return syscall2(posix.Sys.rt_sigsuspend, @intFromPtr(mask), @sizeOf(u64));
}

/// Consume one matching signal, optionally returning the sender and value.
pub fn sigtimedwait(set: *const u64, info: ?*posix.SigInfo, timeout: ?*const posix.Timespec) i64 {
    return syscall4(posix.Sys.rt_sigtimedwait, @intFromPtr(set), @intFromPtr(info), @intFromPtr(timeout), @sizeOf(u64));
}

/// Install an alternate signal stack or query the current one.
pub fn sigaltstack(stack: ?*const posix.SigStack, old: ?*posix.SigStack) i64 {
    return syscall2(posix.Sys.sigaltstack, @intFromPtr(stack), @intFromPtr(old));
}

/// Create a Linux child or thread from the versioned clone3 record.
pub fn clone3(request: *const posix.CloneArgs) i64 {
    return syscall2(posix.Sys.clone3, @intFromPtr(request), @sizeOf(posix.CloneArgs));
}

/// Forks the calling process using Copy-on-Write (`SYS_clone`), returning `0` in child and child PID in parent.
pub inline fn fork() i64 {
    return syscall2(posix.Sys.clone, posix.SIGCHLD, 0);
}

/// Replaces the current process image with the ELF64 binary at `path`.
pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) i64 {
    return syscall3(posix.Sys.execve, @intFromPtr(path), @intFromPtr(argv), @intFromPtr(envp));
}

/// Wait for selected child transitions. WNOWAIT preserves a matching record.
pub fn waitid(kind: u32, id: u32, info: *posix.SigInfo, options: u32) i64 {
    return waitidUsage(kind, id, info, options, null);
}

/// Use the Linux fifth argument to inspect a selected child's resources.
pub fn waitidUsage(kind: u32, id: u32, info: ?*posix.SigInfo, options: u32, usage: ?*posix.Rusage) i64 {
    return syscall6(posix.Sys.waitid, kind, id, @intFromPtr(info), options, @intFromPtr(usage), 0);
}

/// Waits for a child process (`pid = -1` for any child), writing its encoded status into `wstatus`.
pub fn wait4(pid: i32, wstatus: ?*i32, options: u32) i64 {
    return wait4Usage(pid, wstatus, options, null);
}

/// Collect a child status with its CPU time, faults, switches and memory peak.
pub fn wait4Usage(pid: i32, wstatus: ?*i32, options: u32, usage: ?*posix.Rusage) i64 {
    return syscall4(posix.Sys.wait4, @bitCast(@as(i64, pid)), @intFromPtr(wstatus), options, @intFromPtr(usage));
}

/// Terminates the calling process with exit code `code`.
pub fn exitGroup(code: u8) noreturn {
    _ = syscall1(posix.Sys.exit_group, code);
    @trap();
}

/// Read Linux uptime in seconds, memory in mem_unit units and the task count.
pub fn sysinfo(info: *posix.SysInfo) i64 {
    return syscall1(posix.Sys.sysinfo, @intFromPtr(info));
}

/// Select an Internet socket's link before binding, or clear it with zero.
pub fn bindInterface(fd: i32, index: u32) i64 {
    return setsockopt(fd, posix.SOL_SOCKET, posix.SO_BINDTOIFINDEX, @import("std").mem.asBytes(&index));
}

/// Read the interface selection shared by aliases of the socket.
pub fn boundInterface(fd: i32) i64 {
    var value: u32 = 0;
    var len: u32 = @sizeOf(u32);
    const rc = getsockopt(fd, posix.SOL_SOCKET, posix.SO_BINDTOIFINDEX, @import("std").mem.asBytes(&value), &len);
    return if (rc < 0) rc else value;
}

/// Change a shared or exclusive lock on the entire open description.
pub fn flock(fd: i32, operation: u32) i64 {
    return syscall2(posix.Sys.flock, @bitCast(@as(i64, fd)), operation);
}

/// Submit a POSIX or OFD lock operation. Queries update the record in place.
pub fn recordLock(fd: i32, command: u32, record: *posix.Flock) i64 {
    return syscall3(posix.Sys.fcntl, @bitCast(@as(i64, fd)), command, @intFromPtr(record));
}
