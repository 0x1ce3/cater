//! Layer 4 Linux RISC-V 64 POSIX Syscall Personality (`posix_linux`).
//!
//! Implements upstream Linux `asm-generic/unistd.h` syscalls on top of Cater's
//! Layer 2/3 primitives (`mm.usercopy`, `mm.AddressSpace`, `subsystems.vfs`,
//! `subsystems.proc`). Never dereferences raw user pointers: all user memory
//! transfers pass through permanent `SUM=0` `mm.usercopy`.

const io_wait = @import("../ke/sync/io_wait.zig");
const std = @import("std");
const mem = std.mem;
const hal = @import("../hal/hal.zig");
const mm_slab = @import("../mm/slab.zig");
const mm_frame = @import("../mm/frame.zig");
const mm_as = @import("../mm/address_space.zig");
const mm_usercopy = @import("../mm/usercopy.zig");
const time = @import("../ke/time.zig");
const scheduler = @import("../ke/sched/scheduler.zig");
const vfs = @import("../subsystems/vfs/mod.zig");
const entropy = @import("../subsystems/entropy.zig");
const Socket = @import("../subsystems/net/socket.zig").Socket;
const datagram = @import("../subsystems/net/udp.zig");
const Address = datagram.Address;
const ip_options = @import("../subsystems/net/ip_options.zig");
const max_payload = @import("../abi/native.zig").udp_max_payload;
const mappings = @import("../subsystems/proc/file_mappings.zig");
const proc_mod = @import("../subsystems/proc/process.zig");
const fd_table_mod = @import("../subsystems/proc/fd_table.zig");
const posix = @import("../abi/posix.zig");
const signals = @import("signals.zig");
const threads = @import("threads.zig");

const Process = proc_mod.Process;
const Errno = posix.Errno;
const negErrno = posix.negErrno;

/// Dispatches a Linux RISC-V 64 POSIX syscall.
///
/// Returns `null` when `execve` has already replaced the entire `TrapFrame`,
/// or a signed syscall return value to place in `a0`.
/// A thread-owned scratch page leaves room on the guarded kernel stack
/// for filesystem calls interrupted by timer traps.
pub noinline fn dispatch(proc: *Process, frame: *hal.Trap.TrapFrame, nr: u64, args: [6]u64) ?i64 {
    return switch (nr) {
        posix.Sys.fcntl => sysFcntl(proc, args[0], args[1], args[2]),
        posix.Sys.ioctl => sysIoctl(proc, args[0], args[1], args[2]),
        posix.Sys.sendfile => sysSendfile(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.kill...posix.Sys.rt_sigreturn => signals.dispatch(proc, frame, nr, args),
        posix.Sys.ppoll => sysPpoll(proc, args),
        posix.Sys.socket => sysSocket(proc, args[0], args[1], args[2]),
        posix.Sys.getsockname, posix.Sys.getpeername, posix.Sys.getsockopt, posix.Sys.setsockopt => sysSocketInfo(proc, nr, args),
        posix.Sys.bind, posix.Sys.listen, posix.Sys.accept, posix.Sys.accept4 => sysServer(proc, nr, args),
        posix.Sys.sendto, posix.Sys.recvfrom => sysSocketIo(proc, nr, args),
        posix.Sys.connect => sysConnect(proc, args[0], args[1], args[2]),
        posix.Sys.shutdown => sysShutdown(proc, args[0], args[1]),
        posix.Sys.getcwd => sysGetcwd(proc, args[0], args[1]),
        posix.Sys.dup => sysDup(proc, args[0]),
        posix.Sys.dup3 => sysDup3(proc, args[0], args[1], args[2]),
        posix.Sys.mkdirat => sysMkdirat(proc, args[0], args[1], args[2]),
        posix.Sys.renameat2 => sysRenameat2(proc, args),
        posix.Sys.truncate, posix.Sys.ftruncate => sysResize(proc, nr, args[0], args[1]),
        posix.Sys.fsync, posix.Sys.fdatasync => sysFsync(proc, args[0]),
        posix.Sys.unlinkat => sysUnlinkat(proc, args[0], args[1], args[2]),
        posix.Sys.fchdir => sysFchdir(proc, args[0]),
        posix.Sys.chdir => sysChdir(proc, args[0]),
        posix.Sys.openat => sysOpenat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.close => sysClose(proc, args[0]),
        posix.Sys.pipe2 => sysPipe2(proc, args[0], args[1]),
        posix.Sys.getdents64 => sysGetdents64(proc, args[0], args[1], args[2]),
        posix.Sys.lseek => sysLseek(proc, args[0], args[1], args[2]),
        posix.Sys.read => sysRead(proc, args[0], args[1], args[2]),
        posix.Sys.pread64 => sysPread(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.getrandom => sysGetrandom(proc, args[0], args[1], args[2]),
        posix.Sys.write => sysWrite(proc, args[0], args[1], args[2]),
        posix.Sys.readv, posix.Sys.writev, posix.Sys.sendmsg, posix.Sys.recvmsg, posix.Sys.sendmmsg, posix.Sys.recvmmsg => sysVector(proc, nr, args),
        posix.Sys.fstatat => sysFstatat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.fstat => sysFstat(proc, args[0], args[1]),
        posix.Sys.exit, posix.Sys.exit_group => {
            const code: i32 = @truncate(@as(i64, @bitCast(args[0])));
            if (nr == posix.Sys.exit) proc_mod.exitThread(code);
            proc_mod.exitCurrent(code);
        },
        posix.Sys.set_tid_address => blk: {
            const task = proc_mod.currentTask();
            task.clear_child_tid = args[0];
            break :blk task.tid;
        },
        posix.Sys.futex => threads.operate(proc, args) catch |err| return mapError(err),
        posix.Sys.set_robust_list, posix.Sys.get_robust_list, posix.Sys.getcpu, posix.Sys.sched_getaffinity => threads.query(proc, nr, args) catch |err| return mapError(err),
        posix.Sys.nanosleep => signals.sleep(proc, posix.CLOCK_MONOTONIC, 0, args[0], args[1]),
        posix.Sys.clock_nanosleep => signals.sleep(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.clock_gettime => sysClockGettime(proc, args[0], args[1]),
        posix.Sys.sched_yield => blk: {
            scheduler.yield();
            break :blk 0;
        },
        posix.Sys.uname => sysUname(proc, args[0]),
        posix.Sys.umask => proc.creation_mask.swap(@intCast(args[0] & 0o777), .monotonic),
        // Cater has one identity. Keep stat, auxv and the direct queries in sync.
        posix.Sys.getuid, posix.Sys.geteuid, posix.Sys.getgid, posix.Sys.getegid => 0,
        posix.Sys.getpid => proc.pid,
        posix.Sys.gettid => proc_mod.currentTask().tid,
        posix.Sys.getppid => @intCast(proc_mod.parentId(proc)),
        posix.Sys.brk => @intCast(proc.address_space.sysBrk(args[0])),
        posix.Sys.mincore => sysMincore(proc, args[0], args[1], args[2]),
        posix.Sys.msync => sysMsync(proc, args[0], args[1], args[2]),
        posix.Sys.munmap => sysMunmap(proc, args[0], args[1]),
        posix.Sys.mprotect => sysMprotect(proc, args[0], args[1], args[2]),
        posix.Sys.clone => if (args[0] == posix.SIGCHLD and args[1] == 0)
            sysClone(proc, frame)
        else
            proc_mod.cloneThread(proc, frame, args) catch |err| return mapError(err),
        posix.Sys.execve => sysExecve(proc, frame, args[0], args[1], args[2]),
        posix.Sys.mmap => sysMmap(proc, args[0], args[1], args[2], args[3], args[4], args[5]),
        posix.Sys.wait4 => sysWait4(proc, args[0], args[1], args[2]),
        else => negErrno(.ENOSYS),
    };
}

fn mapError(err: anyerror) i64 {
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
        error.BadFd => negErrno(.EBADF),
        error.TooManyOpenFiles => negErrno(.EMFILE),
        error.OutOfMemory, error.OutOfVirtualSpace, error.ProcessTableFull => negErrno(.ENOMEM),
        error.NoChild => negErrno(.ECHILD),
        error.TooManyArguments, error.StackOverflow => negErrno(.E2BIG),
        error.InvalidElf, error.UnsupportedArch, error.WxViolation, error.SegmentOutOfBounds => negErrno(.ENOEXEC),
        else => negErrno(.EINVAL),
    };
}

fn sysIoctl(proc: *Process, raw: u64, request: u64, arg: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (request != posix.TIOCGWINSZ or !vfs.devfs.isConsole(file.vnode)) return negErrno(.ENOTTY);
    // The serial console has no host resize channel.
    const size = posix.Winsize{ .rows = 24, .cols = 80 };
    mm_usercopy.writeUserValue(posix.Winsize, proc.address_space, arg, &size) catch |e| return mapError(e);
    return 0;
}

fn sysFcntl(proc: *Process, raw: u64, cmd: u64, arg: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    if (cmd == posix.F_GETFD or cmd == posix.F_SETFD) {
        const value = proc.fd_table.closeExecFlag(fd, if (cmd == posix.F_SETFD) arg & posix.FD_CLOEXEC != 0 else null) catch |err| return mapError(err);
        return if (cmd == posix.F_GETFD and value) posix.FD_CLOEXEC else 0;
    }
    if (cmd == posix.F_DUPFD or cmd == posix.F_DUPFD_CLOEXEC) {
        if (arg >= fd_table_mod.max_fds) return negErrno(.EINVAL);
        return proc.fd_table.dup(fd, @intCast(arg), cmd == posix.F_DUPFD_CLOEXEC) catch |err| return mapError(err);
    }
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const fixed = file.flags & (posix.O_ACCMODE | posix.O_APPEND | posix.O_DIRECTORY);
    const mode = file.nonblockingFlag();
    if (cmd == posix.F_GETFL) {
        const enabled = if (mode) |bit| bit.load(.monotonic) else file.flags & posix.O_NONBLOCK != 0;
        return if (enabled) fixed | posix.O_NONBLOCK else fixed;
    }
    if (cmd != posix.F_SETFL) return negErrno(.EINVAL);
    if (arg & ~@as(u64, posix.O_ACCMODE | posix.O_NONBLOCK) != 0) return negErrno(.EINVAL);
    const bit = mode orelse return negErrno(.EOPNOTSUPP);
    bit.store(arg & posix.O_NONBLOCK != 0, .monotonic);
    return 0;
}

fn pollOne(proc: *Process, entry: posix.PollFd, waiter: ?*io_wait.Waiter) u16 {
    if (entry.fd < 0) return 0;
    const file = proc.fd_table.getRetained(@intCast(entry.fd)) catch return posix.POLLNVAL;
    defer file.release();
    const node = file.vnode;
    const ready = if (node.ops.poll) |snapshot| snapshot(node, waiter) else posix.POLLIN | posix.POLLOUT;
    return entry.result(ready);
}

// Snapshot descriptors once. Each socket can add a role and transport key.
// Reacquire descriptions on each wake so close and replacement are visible.
noinline fn sysPpoll(proc: *Process, args: [6]u64) i64 {
    if (args[1] > fd_table_mod.max_fds) return negErrno(.EINVAL);
    const space = proc.address_space;
    if (args[3] != 0) {
        if (args[4] != @sizeOf(u64)) return negErrno(.EINVAL);
        const set = mm_usercopy.readUserValue(u64, space, args[3]) catch return negErrno(.EFAULT);
        proc_mod.signal.setMask(proc, set, true);
    }
    const deadline = if (args[2] != 0) blk: {
        const ts = mm_usercopy.readUserValue(posix.Timespec, space, args[2]) catch |err| return mapError(err);
        break :blk time.uptimeUs() +| (ts.waitMicros() catch return negErrno(.EINVAL));
    } else std.math.maxInt(u64);
    var storage: [fd_table_mod.max_fds]posix.PollFd = undefined;
    const entries = storage[0..args[1]];
    if (entries.len != 0) mm_usercopy.copyFromUser(space, mem.sliceAsBytes(entries), args[0]) catch |err| return mapError(err);
    var keys: [2 * fd_table_mod.max_fds + 2]usize = undefined;
    var count: i64 = 0;
    while (true) {
        var waiter = io_wait.Waiter{ .keys = &keys };
        defer waiter.cancel();
        const can_wait = time.uptimeUs() < deadline;
        if (can_wait and entries.len != 0) waiter.watch(&proc.fd_table);
        scheduler.currentThread().io_stats.scans +|= 1;
        for (entries) |*entry| {
            entry.revents = pollOne(proc, entry.*, if (can_wait) &waiter else null);
            count += @intFromBool(entry.revents != 0);
        }
        if (count != 0 or !can_wait) break;
        waiter.waitInterruptible(deadline) catch return negErrno(.EINTR);
    }
    for (entries, 0..) |*entry, i| {
        const out = args[0] + i * @sizeOf(posix.PollFd) + @offsetOf(posix.PollFd, "revents");
        mm_usercopy.writeUserValue(u16, space, out, &entry.revents) catch |err| return mapError(err);
    }
    return count;
}

fn sysSocket(proc: *Process, domain: u64, kind: u64, protocol: u64) i64 {
    if (domain != posix.AF_INET) return negErrno(.EAFNOSUPPORT);
    const type_mask: u64 = 0xf;
    if (kind & ~(type_mask | posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    const expected = switch (kind & type_mask) {
        posix.SOCK_STREAM => posix.IPPROTO_TCP,
        posix.SOCK_DGRAM => posix.IPPROTO_UDP,
        else => return negErrno(.ESOCKTNOSUPPORT),
    };
    if (protocol != 0 and protocol != expected) return negErrno(.EPROTONOSUPPORT);
    const file = Socket.create(mm_slab.allocator(), expected == posix.IPPROTO_UDP) catch |err| return mapError(err);
    defer file.release();
    Socket.fromFile(file).?.nonblocking.store(kind & posix.SOCK_NONBLOCK != 0, .monotonic);
    const fd = proc.fd_table.allocFd(file, 0, kind & posix.SOCK_CLOEXEC != 0) catch |err| return mapError(err);
    return @intCast(fd);
}

fn sysConnect(proc: *Process, fd_raw: u64, address: u64, len: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const peer = (readPeer(proc, address, len, socket.asDatagram() != null) catch |err| return mapError(err)) orelse {
        socket.asDatagram().?.connect(null) catch |err| return mapError(err);
        return 0;
    };
    socket.connect(peer.ip, peer.port) catch |err| return mapError(err);
    return 0;
}

fn readAddress(proc: *Process, address: u64, len: u64) !Address {
    return (try readPeer(proc, address, len, false)).?;
}

fn readPeer(proc: *Process, address: u64, len: u64, allow_disconnect: bool) !?Address {
    // A family-only AF_UNSPEC address disconnects an IPv4 datagram socket.
    if (len < 2 or len > 128 or (!allow_disconnect and len < @sizeOf(posix.SockAddrIn))) return error.InvalidArgument;
    var storage: [128]u8 = undefined;
    try mm_usercopy.copyFromUser(proc.address_space, storage[0..len], address);
    if (allow_disconnect and mem.bytesToValue(u16, storage[0..2]) == posix.AF_UNSPEC) return null;
    if (len < @sizeOf(posix.SockAddrIn)) return error.InvalidArgument;
    const peer = mem.bytesToValue(posix.SockAddrIn, storage[0..@sizeOf(posix.SockAddrIn)]);
    if (peer.sin_family != posix.AF_INET) return error.AddressFamilyUnsupported;
    return .{ .ip = peer.addressValue(), .port = peer.portValue() };
}

fn writeAddress(proc: *Process, addr_va: u64, len_va: u64, address: Address) !void {
    const space = proc.address_space;
    const capacity = try mm_usercopy.readUserValue(i32, space, len_va);
    if (capacity < 0) return error.InvalidArgument;
    const addr = posix.SockAddrIn.init(address.ip, address.port);
    const len: u32 = @sizeOf(posix.SockAddrIn);
    const size = @min(@as(u32, @intCast(capacity)), len);
    if (size != 0) try mm_usercopy.copyToUser(space, addr_va, mem.asBytes(&addr)[0..size]);
    // The output length reports the full address even on truncation.
    try mm_usercopy.writeUserValue(u32, space, len_va, &len);
}

fn sysSocketInfo(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (nr == posix.Sys.getsockname or nr == posix.Sys.getpeername) {
        const address = socket.endpoint(nr == posix.Sys.getpeername) catch |err| return mapError(err);
        writeAddress(proc, args[1], args[2], address) catch |err| return mapError(err);
        return 0;
    }
    if (socket.asDatagram() != null) {
        if (ip_options.Option.lookup(args[1], args[2])) |option| {
            if (nr == posix.Sys.setsockopt) {
                if (args[4] == 0 or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
                const value: i32 = if (args[4] >= @sizeOf(i32))
                    mm_usercopy.readUserValue(i32, proc.address_space, args[3]) catch |err| return mapError(err)
                else if (args[1] == posix.IPPROTO_IP)
                    mm_usercopy.readUserValue(u8, proc.address_space, args[3]) catch |err| return mapError(err)
                else
                    return negErrno(.EINVAL);
                socket.setIpOption(option, value) catch |err| return mapError(err);
            } else {
                const value = socket.ipOptions().get(option);
                writeOption(proc, args[3], args[4], mem.asBytes(&value)) catch |err| return mapError(err);
            }
            return 0;
        }
    }
    if (args[1] != posix.SOL_SOCKET) return negErrno(.ENOPROTOOPT);
    const space = proc.address_space;
    if (nr == posix.Sys.setsockopt) {
        if (args[2] != posix.SO_RCVTIMEO) return negErrno(.ENOPROTOOPT);
        if (args[4] < @sizeOf(posix.Timeval) or args[4] > std.math.maxInt(i32)) return negErrno(.EINVAL);
        const value = mm_usercopy.readUserValue(posix.Timeval, space, args[3]) catch |err| return mapError(err);
        socket.receive_timeout.store(value.toMicros() catch return negErrno(.EINVAL), .monotonic);
        return 0;
    }
    const kind: u32 = if (socket.asDatagram() != null) posix.SOCK_DGRAM else posix.SOCK_STREAM;
    const timeout = posix.Timeval.fromMicros(socket.receive_timeout.load(.monotonic));
    const listening: u32 = @intFromBool(args[2] == posix.SO_ACCEPTCONN and socket.isListening());
    var pending: u32 = 0;
    if (args[2] == posix.SO_ERROR) {
        if (socket.takeError()) |err| pending = @intCast(-mapError(err));
    }
    const value: []const u8 = switch (args[2]) {
        posix.SO_ERROR => mem.asBytes(&pending),
        posix.SO_ACCEPTCONN => mem.asBytes(&listening),
        posix.SO_TYPE => mem.asBytes(&kind),
        posix.SO_RCVTIMEO => mem.asBytes(&timeout),
        else => return negErrno(.ENOPROTOOPT),
    };
    writeOption(proc, args[3], args[4], value) catch |err| {
        if (pending != 0) socket.finishError(false);
        return mapError(err);
    };
    if (pending != 0) socket.finishError(true);
    return 0;
}

fn writeOption(proc: *Process, addr: u64, len: u64, value: []const u8) !void {
    const space = proc.address_space;
    const capacity = try mm_usercopy.readUserValue(i32, space, len);
    if (capacity < 0) return error.InvalidArgument;
    const size: u32 = @intCast(@min(@as(u32, @intCast(capacity)), value.len));
    if (size != 0) try mm_usercopy.copyToUser(space, addr, value[0..size]);
    try mm_usercopy.writeUserValue(u32, space, len, &size);
}

// Snapshot all vectors first. Publish payload, result fields and any batch
// length while the transport still owns the packet or reserved byte prefix.
const MessageDestination = struct {
    proc: *Process,
    vectors: []const posix.IoVec,
    address: u64 = 0,
    address_len: u64 = 0,
    message: u64 = 0,
    name_capacity: u32 = 0,
    control: u64 = 0,
    control_capacity: u64 = 0,
    options: ip_options.Options = .{},
    metadata: ?datagram.Metadata = null,
    copied: usize = 0,
    batch: ?*Batch = null,
    full_length: bool = false,

    fn deliver(self: *MessageDestination, packet: *const datagram.Packet) !void {
        self.metadata = packet.metadata;
        try self.publish(packet.source, packet.data[0..packet.len]);
    }

    fn deliverStream(self: *MessageDestination, bytes: []const u8) !void {
        try self.publish(null, bytes);
    }

    fn publish(self: *MessageDestination, source: ?Address, bytes: []const u8) !void {
        const space = self.proc.address_space;
        for (self.vectors) |vec| {
            if (self.copied == bytes.len) break;
            const size = @min(bytes.len - self.copied, vec.iov_len);
            if (size == 0) continue;
            try mm_usercopy.copyToUser(space, vec.iov_base, bytes[self.copied..][0..size]);
            self.copied += size;
        }
        if (self.message == 0) {
            if (self.address != 0) {
                if (source) |src| {
                    try writeAddress(self.proc, self.address, self.address_len, src);
                } else {
                    const len: u32 = 0;
                    try mm_usercopy.writeUserValue(u32, space, self.address_len, &len);
                }
            }
        } else {
            const len: u32 = if (self.address != 0 and source != null) @sizeOf(posix.SockAddrIn) else 0;
            const size = @min(self.name_capacity, len);
            if (size != 0) {
                const address = posix.SockAddrIn.init(source.?.ip, source.?.port);
                try mm_usercopy.copyToUser(space, self.address, mem.asBytes(&address)[0..size]);
            }
            try mm_usercopy.writeUserValue(u32, space, self.message + @offsetOf(posix.MsgHdr, "msg_namelen"), &len);
            var control_len: u64 = 0;
            var flags: u32 = if (self.copied < bytes.len) posix.MSG_TRUNC else 0;
            if (self.metadata) |metadata| {
                var bytes_out: [ip_options.max_receive]u8 = undefined;
                const capacity = @min(bytes_out.len, self.control_capacity);
                const controls = self.options.receive(metadata, bytes_out[0..capacity]);
                if (controls.used != 0) try mm_usercopy.copyToUser(space, self.control, bytes_out[0..controls.used]);
                if (controls.truncated) flags |= posix.MSG_CTRUNC;
                control_len = controls.used;
            }
            try mm_usercopy.writeUserValue(u64, space, self.message + @offsetOf(posix.MsgHdr, "msg_controllen"), &control_len);
            try mm_usercopy.writeUserValue(u32, space, self.message + @offsetOf(posix.MsgHdr, "msg_flags"), &flags);
            // Publish the byte count before the queue head is released.
            if (self.batch) |batch| {
                const n: u32 = @intCast(if (self.full_length) bytes.len else self.copied);
                try mm_usercopy.writeUserValue(u32, space, batch.result, &n);
                batch.received = true;
            }
        }
    }

    fn receive(self: *MessageDestination, socket: *Socket, flags: u64) i64 {
        const udp = socket.asDatagram();
        const supported: u64 = posix.MSG_PEEK | posix.MSG_DONTWAIT | (if (udp != null) posix.MSG_TRUNC else @as(u32, 0));
        if (flags & ~supported != 0) return negErrno(.EOPNOTSUPP);
        var no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
        var wait = socket.receive_timeout.load(.monotonic);
        if (self.batch) |batch| {
            if (batch.deadline) |deadline| {
                const remaining = deadline -| time.uptimeUs();
                if (remaining == 0) no_wait = true;
                if (wait == 0 or remaining < wait) wait = remaining;
            }
        }
        if (udp == null) {
            const capacity = vectorLength(self.vectors);
            const n = socket.receiveStream(capacity, wait, no_wait, flags & posix.MSG_PEEK != 0, self, deliverStream) catch |err| return mapError(err);
            // EOF and zero-length reads have no reserved data to deliver.
            if (n == 0) self.publish(null, "") catch |err| return mapError(err);
            if (self.batch) |batch| batch.stop = n == 0;
            return @intCast(n);
        }
        if (self.message != 0) self.options = socket.ipOptions();
        self.full_length = flags & posix.MSG_TRUNC != 0;
        const size = udp.?.receive(flags & posix.MSG_PEEK != 0, no_wait, wait, self, deliver) catch |err| return mapError(err);
        // A drained SHUT_RD socket has no packet to publish. Do not expose
        // stale header fields or count EOF as a zero-length batch member.
        if (self.metadata == null and self.batch == null)
            self.publish(null, "") catch |err| return mapError(err);
        return @intCast(if (self.full_length) size else self.copied);
    }
};

fn vectorLength(vectors: []const posix.IoVec) usize {
    var length: usize = 0;
    for (vectors) |vec| length +|= vec.iov_len;
    return length;
}

const SendTarget = struct {
    address: u64 = 0,
    length: u64 = 0,
    control: u64 = 0,
    control_len: u64 = 0,
};

// A single transport operation can make short progress across vector
// boundaries. Never skip a short suffix to send the next batch element.
noinline fn sendMessage(proc: *Process, socket: *Socket, vectors: []const posix.IoVec, target: SendTarget, flags: u64, batch: ?*Batch) i64 {
    if (flags & ~@as(u64, posix.MSG_DONTWAIT | posix.MSG_NOSIGNAL) != 0) return negErrno(.EOPNOTSUPP);
    if (socket.asDatagram() != null) return sendPacket(proc, socket, vectors, target, flags);
    if (target.control_len != 0) return negErrno(.EOPNOTSUPP);
    if (target.address != 0 and target.length != 0) return negErrno(.EISCONN);
    const payload = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var used: usize = 0;
    for (vectors) |vec| {
        const n = @min(payload.len - used, vec.iov_len);
        if (n == 0) continue;
        mm_usercopy.copyFromUser(proc.address_space, payload[used..][0..n], vec.iov_base) catch |err| return mapError(err);
        used += n;
        if (used == payload.len) break;
    }
    const no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
    const count = socket.sendStream(payload[0..used], no_wait) catch |err| return mapError(err);
    if (batch) |b| b.stop = count < vectorLength(vectors);
    return @intCast(count);
}

noinline fn sendPacket(proc: *Process, socket: *Socket, vectors: []const posix.IoVec, target: SendTarget, flags: u64) i64 {
    const peer = if (target.address == 0) null else readAddress(proc, target.address, target.length) catch |err| return mapError(err);
    var control: [ip_options.max_send]u8 = undefined;
    if (target.control_len > control.len) return negErrno(.EMSGSIZE);
    const bytes = control[0..target.control_len];
    if (bytes.len != 0) mm_usercopy.copyFromUser(proc.address_space, bytes, target.control) catch |err| return mapError(err);
    const options = socket.ipOptions().transmit(bytes) catch |err| return mapError(err);
    var payload: [max_payload]u8 = undefined;
    var used: usize = 0;
    for (vectors) |vec| {
        if (vec.iov_len == 0) continue;
        if (vec.iov_len > payload.len - used) return negErrno(.EMSGSIZE);
        mm_usercopy.copyFromUser(proc.address_space, payload[used..][0..vec.iov_len], vec.iov_base) catch |err| return mapError(err);
        used += vec.iov_len;
    }
    const no_wait = socket.nonblocking.load(.monotonic) or flags & posix.MSG_DONTWAIT != 0;
    socket.asDatagram().?.send(peer, payload[0..used], options, no_wait) catch |err| return mapError(err);
    return @intCast(used);
}

fn sysServer(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (nr == posix.Sys.bind) {
        const local = readAddress(proc, args[1], args[2]) catch |err| return mapError(err);
        socket.bind(local) catch |err| return mapError(err);
        return 0;
    }
    if (nr == posix.Sys.listen) {
        socket.listen(args[1]) catch |err| return mapError(err);
        return 0;
    }
    const flags = if (nr == posix.Sys.accept4) args[3] else 0;
    if (flags & ~@as(u64, posix.SOCK_CLOEXEC | posix.SOCK_NONBLOCK) != 0) return negErrno(.EINVAL);
    if (args[1] != 0) {
        const len = mm_usercopy.readUserValue(i32, proc.address_space, args[2]) catch |err| return mapError(err);
        if (len < 0) return negErrno(.EINVAL);
    }
    return acceptSocket(proc, socket, args[1], args[2], flags) catch |err| mapError(err);
}

// Reserve before dequeuing so EMFILE leaves the connection available. The
// descriptor becomes visible only after the peer copy has succeeded.
fn acceptSocket(proc: *Process, socket: *Socket, address: u64, length: u64, flags: u64) !i64 {
    const fd = try proc.fd_table.reserveFd();
    errdefer proc.fd_table.finishReservation(fd, null, false);
    const child = try socket.accept();
    defer child.release();
    if (address != 0) {
        const peer = try Socket.fromFile(child).?.endpoint(true);
        try writeAddress(proc, address, length, peer);
    }
    Socket.fromFile(child).?.nonblocking.store(flags & posix.SOCK_NONBLOCK != 0, .monotonic);
    proc.fd_table.finishReservation(fd, child, flags & posix.SOCK_CLOEXEC != 0);
    return @intCast(fd);
}

noinline fn sysSocketIo(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const vector = posix.IoVec{ .iov_base = args[1], .iov_len = args[2] };
    if (nr == posix.Sys.sendto) return sendMessage(proc, socket, &.{vector}, .{ .address = args[4], .length = args[5] }, args[3], null);
    var dest = MessageDestination{ .proc = proc, .vectors = &.{vector}, .address = args[4], .address_len = args[5] };
    return dest.receive(socket, args[3]);
}

fn sysShutdown(proc: *Process, fd_raw: u64, how: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    socket.shutdown(how) catch |err| return mapError(err);
    return 0;
}

noinline fn sysGetcwd(proc: *Process, buf_va: u64, size: u64) i64 {
    const buf = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const dir = proc.retainCwd();
    defer if (dir) |node| node.release();
    // The reverse walk ends immediately before the reserved terminator.
    const cwd = vfs.mount_mod.pathOf(dir, buf[0 .. buf.len - 1]) catch |e| return mapError(e);
    const need = cwd.len + 1;
    if (size < need) return negErrno(.ERANGE);
    buf[buf.len - 1] = 0;
    mm_usercopy.copyToUser(proc.address_space, buf_va, buf[buf.len - need ..]) catch |e| return mapError(e);
    return @intCast(need);
}

fn sysDup(proc: *Process, old_fd_raw: u64) i64 {
    const old_fd = castFd(old_fd_raw) orelse return negErrno(.EBADF);
    const new_fd = proc.fd_table.dup(old_fd, 0, false) catch |e| return mapError(e);
    return @intCast(new_fd);
}

fn sysDup3(proc: *Process, old_fd_raw: u64, new_fd_raw: u64, flags: u64) i64 {
    const old_fd = castFd(old_fd_raw) orelse return negErrno(.EBADF);
    const new_fd = castFd(new_fd_raw) orelse return negErrno(.EBADF);
    if (old_fd == new_fd or flags & ~@as(u64, posix.O_CLOEXEC) != 0) return negErrno(.EINVAL);
    const cloexec = (flags & posix.O_CLOEXEC) != 0;
    const res = proc.fd_table.dup3(old_fd, new_fd, cloexec) catch |e| return mapError(e);
    return @intCast(res);
}

// Linux ignores the base descriptor for absolute paths. Relative walks
// retain a vnode under the descriptor lock and drop the lock before I/O.
fn pathBase(proc: *Process, raw: u64, path: []const u8) !?*vfs.Vnode {
    if (path.len != 0 and path[0] == '/') return null;
    if (@as(i32, @truncate(@as(i64, @bitCast(raw)))) == posix.AT_FDCWD) return proc.retainCwd();
    const fd = castFd(raw) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    if (path.len != 0 and file.vnode.kind != .directory) return error.NotADirectory;
    file.vnode.retain();
    return file.vnode;
}

fn sysMkdirat(proc: *Process, dirfd_raw: u64, path_va: u64, mode: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    vfs.mkdir(cwd, path, @as(u32, @truncate(mode)) & 0o7777 & ~proc.creation_mask.load(.monotonic)) catch |e| return mapError(e);
    return 0;
}

noinline fn sysRenameat2(proc: *Process, args: [6]u64) i64 {
    if (args[4] & ~@as(u64, posix.RENAME_NOREPLACE) != 0) return negErrno(.EINVAL);
    var src: [256]u8 = undefined;
    var dst: [256]u8 = undefined;
    const old = mm_usercopy.copyStringFromUser(proc.address_space, args[1], &src) catch |e| return mapError(e);
    const new = mm_usercopy.copyStringFromUser(proc.address_space, args[3], &dst) catch |e| return mapError(e);
    const from = pathBase(proc, args[0], old) catch |e| return mapError(e);
    defer if (from) |node| node.release();
    const to = pathBase(proc, args[2], new) catch |e| return mapError(e);
    defer if (to) |node| node.release();
    vfs.rename(from, old, to, new, args[4] != 0) catch |e| return if (e == error.NotSupported) negErrno(.EOPNOTSUPP) else mapError(e);
    return 0;
}

fn resizeFile(node: *vfs.Vnode, size: u64) i64 {
    if (node.kind == .directory) return negErrno(.EISDIR);
    if (node.kind != .file) return negErrno(.EINVAL);
    if (@as(i64, @bitCast(size)) < 0) return negErrno(.EINVAL);
    if (size > std.math.maxInt(u32)) return negErrno(.EFBIG);
    const resize = node.ops.truncate orelse return negErrno(.EROFS);
    resize(node, size) catch |e| return mapError(e);
    return 0;
}

fn sysResize(proc: *Process, nr: u64, target: u64, size: u64) i64 {
    if (nr == posix.Sys.ftruncate) {
        const fd = castFd(target) orelse return negErrno(.EBADF);
        const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
        defer file.release();
        if (file.flags & posix.O_ACCMODE == posix.O_RDONLY) return negErrno(.EINVAL);
        return resizeFile(file.vnode, size);
    }
    var buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, target, &buf) catch |e| return mapError(e);
    const cwd = proc.retainCwd();
    defer if (cwd) |dir| dir.release();
    const node = vfs.mount_mod.resolve(cwd, path) catch |e| return mapError(e);
    defer node.release();
    return resizeFile(node, size);
}

fn sysFsync(proc: *Process, fd_raw: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    const node = file.vnode;
    if (node.kind != .file and node.kind != .directory) return negErrno(.EINVAL);
    if (node.ops.sync) |sync| sync(node, 0, std.math.maxInt(u64)) catch |e| return mapError(e);
    return 0;
}

fn sysUnlinkat(proc: *Process, dirfd_raw: u64, path_va: u64, flags: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    if (flags & ~@as(u64, posix.AT_REMOVEDIR) != 0) return negErrno(.EINVAL);
    const is_dir = (flags & posix.AT_REMOVEDIR) != 0;
    vfs.unlink(cwd, path, is_dir) catch |e| return mapError(e);
    return 0;
}

fn sysChdir(proc: *Process, path_va: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    const base = proc.retainCwd();
    defer if (base) |dir| dir.release();
    const dir = vfs.mount_mod.resolve(base, path) catch |e| return mapError(e);
    defer dir.release();
    if (dir.kind != .directory) return negErrno(.ENOTDIR);
    proc.setCwd(dir);
    return 0;
}

fn sysFchdir(proc: *Process, raw: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (file.vnode.kind != .directory) return negErrno(.ENOTDIR);
    proc.setCwd(file.vnode);
    return 0;
}

fn sysOpenat(proc: *Process, dirfd_raw: u64, path_va: u64, flags_raw: u64, mode_raw: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    const flags: u32 = @truncate(flags_raw);
    const mode: u32 = @as(u32, @truncate(mode_raw)) & 0o7777 & ~proc.creation_mask.load(.monotonic);

    // EMFILE must not leave a created or truncated file behind.
    const fd = proc.fd_table.reserveFd() catch |e| return mapError(e);
    const file = vfs.open(cwd, path, flags, mode) catch |e| {
        proc.fd_table.finishReservation(fd, null, false);
        return mapError(e);
    };
    defer file.release();
    proc.fd_table.finishReservation(fd, file, (flags & posix.O_CLOEXEC) != 0);
    return @intCast(fd);
}

fn sysClose(proc: *Process, fd_raw: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    proc.fd_table.close(fd) catch |e| return mapError(e);
    return 0;
}

fn sysPipe2(proc: *Process, pipefd_va: u64, flags_raw: u64) i64 {
    if (flags_raw & ~@as(u64, posix.O_CLOEXEC | posix.O_NONBLOCK) != 0) return negErrno(.EINVAL);
    const flags: u32 = @truncate(flags_raw);
    const cloexec = (flags & posix.O_CLOEXEC) != 0;

    const pair = vfs.createPipe(flags) catch |e| return mapError(e);
    defer pair.read_file.release();
    defer pair.write_file.release();

    const r_fd = proc.fd_table.allocFd(pair.read_file, 0, cloexec) catch |e| return mapError(e);
    const w_fd = proc.fd_table.allocFd(pair.write_file, 0, cloexec) catch |e| {
        proc.fd_table.close(r_fd) catch {};
        return mapError(e);
    };

    const fds = [2]i32{ @intCast(r_fd), @intCast(w_fd) };
    mm_usercopy.copyToUser(proc.address_space, pipefd_va, mem.asBytes(&fds)) catch |e| {
        proc.fd_table.close(w_fd) catch {};
        proc.fd_table.close(r_fd) catch {};
        return mapError(e);
    };
    return 0;
}

noinline fn sysGetdents64(proc: *Process, fd_raw: u64, dirp_va: u64, count: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    if (file.vnode.kind != .directory) return negErrno(.ENOTDIR);
    const max_bytes: usize = @intCast(@min(count, 4096));
    if (max_bytes < @sizeOf(posix.Dirent64Header) + 2) return negErrno(.EINVAL);

    const kbuf = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var pos: usize = 0;

    const read_entry = file.vnode.ops.readdir orelse return negErrno(.ENOTDIR);
    file.cursor_lock.lock();
    defer file.cursor_lock.unlock();
    var cursor = file.dir_cursor;
    while (true) {
        const maybe_ent = read_entry(file.vnode, cursor) catch |e| return mapError(e);
        const ent = maybe_ent orelse break;

        const name_slice = ent.name();
        const raw_len = @sizeOf(posix.Dirent64Header) + name_slice.len + 1;
        const rec_len = (raw_len + 7) & ~@as(usize, 7);
        if (pos + rec_len > max_bytes) {
            // A long name that cannot fit even once must not look like EOF.
            if (pos == 0) return negErrno(.EINVAL);
            break;
        }

        const hdr = posix.Dirent64Header{
            .d_ino = ent.ino,
            .d_off = @intCast(cursor + 1),
            .d_reclen = @intCast(rec_len),
            .d_type = switch (ent.kind) {
                .file => posix.DT_REG,
                .directory => posix.DT_DIR,
                .char_dev => posix.DT_CHR,
                .fifo => posix.DT_FIFO,
                .socket => posix.DT_SOCK,
            },
        };
        @memset(kbuf[pos .. pos + rec_len], 0);
        @memcpy(kbuf[pos .. pos + @sizeOf(posix.Dirent64Header)], mem.asBytes(&hdr));
        @memcpy(kbuf[pos + @sizeOf(posix.Dirent64Header) ..][0..name_slice.len], name_slice);
        pos += rec_len;
        cursor += 1;
    }

    if (pos > 0) {
        mm_usercopy.copyToUser(proc.address_space, dirp_va, kbuf[0..pos]) catch |e| return mapError(e);
        // Publish only records successfully delivered to the caller.
        file.dir_cursor = cursor;
    }
    return @intCast(pos);
}

fn sysLseek(proc: *Process, fd_raw: u64, offset_raw: u64, whence_raw: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    const new_off = file.seek(@bitCast(offset_raw), @truncate(whence_raw)) catch |e| return mapError(e);
    return @intCast(new_off);
}

// Limit each transfer to a page. A short write must not consume the rest
// of the read, particularly on a nonblocking pipe with little free space.
noinline fn sysSendfile(proc: *Process, out_raw: u64, in_raw: u64, offset_va: u64, count: u64) i64 {
    const src = proc.fd_table.getRetained(castFd(in_raw) orelse return negErrno(.EBADF)) catch |e| return mapError(e);
    defer src.release();
    const dst = proc.fd_table.getRetained(castFd(out_raw) orelse return negErrno(.EBADF)) catch |e| return mapError(e);
    defer dst.release();
    if (src.flags & posix.O_ACCMODE == posix.O_WRONLY or dst.flags & posix.O_ACCMODE == posix.O_RDONLY)
        return negErrno(.EBADF);
    if (src.vnode.kind != .file or src.vnode == dst.vnode or dst.flags & posix.O_APPEND != 0)
        return negErrno(.EINVAL);
    var offset: u64 = 0;
    if (offset_va != 0) {
        offset = mm_usercopy.readUserValue(u64, proc.address_space, offset_va) catch |e| return mapError(e);
        if (offset > std.math.maxInt(i64)) return negErrno(.EINVAL);
        // Validate both ends before a write can escape to the destination.
        for ([_]u64{ offset_va, offset_va + 7 }) |va| {
            const pa = proc.address_space.pinUserPageForCopy(va, true) orelse return negErrno(.EFAULT);
            _ = mm_frame.decRef(pa);
        }
    }
    if (count == 0) return 0;
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const written = src.transferTo(dst, if (offset_va != 0) offset else null, bounce[0..@min(count, bounce.len)]) catch |e| return mapError(e);
    if (offset_va != 0 and written > 0) {
        const next = offset + written;
        mm_usercopy.writeUserValue(u64, proc.address_space, offset_va, &next) catch |e| return mapError(e);
    }
    return @intCast(written);
}

noinline fn sysGetrandom(proc: *Process, buf_va: u64, count: u64, flags: u64) i64 {
    const random = flags & posix.GRND_RANDOM != 0;
    if (flags & ~@as(u64, posix.GRND_RANDOM | posix.GRND_NONBLOCK | posix.GRND_INSECURE) != 0 or
        (random and flags & posix.GRND_INSECURE != 0)) return negErrno(.EINVAL);
    if (count == 0) return 0;
    if (!entropy.present()) return negErrno(.ENODEV);
    const len: usize = @intCast(@min(count, if (random) @as(u64, 512) else mm_as.page_size));
    // Check both pages of a crossing request before consuming any input.
    const last = std.math.add(u64, buf_va, len - 1) catch return negErrno(.EFAULT);
    if (buf_va < mm_as.user_va_min or last >= mm_as.user_va_max) return negErrno(.EFAULT);
    const first_pa = proc.address_space.pinUserPageForCopy(buf_va, true) orelse return negErrno(.EFAULT);
    _ = mm_frame.decRef(first_pa);
    if (buf_va / mm_as.page_size != last / mm_as.page_size) {
        const last_pa = proc.address_space.pinUserPageForCopy(last, true) orelse return negErrno(.EFAULT);
        _ = mm_frame.decRef(last_pa);
    }
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    defer std.crypto.secureZero(u8, bounce[0..len]);
    const mode: entropy.Mode = if (flags & posix.GRND_NONBLOCK != 0) .nonblocking else if (len <= 256 and !random) .exact else .stream;
    const n = entropy.read(bounce[0..len], mode) catch |err| return mapError(err);
    mm_usercopy.copyToUser(proc.address_space, buf_va, bounce[0..n]) catch |err| return mapError(err);
    return @intCast(n);
}

noinline fn sysPread(proc: *Process, raw: u64, dest: u64, count: u64, offset: u64) i64 {
    if (offset > std.math.maxInt(i64)) return negErrno(.EINVAL);
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (file.flags & posix.O_ACCMODE == posix.O_WRONLY) return negErrno(.EBADF);
    const buf = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const n = file.readAt(offset, buf[0..@min(count, buf.len)]) catch |e| return mapError(e);
    if (n != 0) mm_usercopy.copyToUser(proc.address_space, dest, buf[0..n]) catch |err| return mapError(err);
    return @intCast(n);
}

noinline fn sysRead(proc: *Process, fd_raw: u64, buf_va: u64, count: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    if (count == 0) return 0;
    // Validate that the target user buffer is writable BEFORE potentially blocking on console/pipe I/O.
    const check_end = std.math.add(u64, buf_va, count) catch return negErrno(.EFAULT);
    if (buf_va < mm_as.user_va_min or check_end > mm_as.user_va_max) return negErrno(.EFAULT);
    const first_pa = proc.address_space.pinUserPageForCopy(buf_va, true) orelse return negErrno(.EFAULT);
    _ = mm_frame.decRef(first_pa);

    if (Socket.fromFile(file)) |socket| {
        if (socket.asDatagram() != null) {
            var dest = MessageDestination{ .proc = proc, .vectors = &.{.{ .iov_base = buf_va, .iov_len = count }} };
            return dest.receive(socket, 0);
        }
        // A usercopy fault must leave the receive cursor unchanged.
        const dest = mm_usercopy.ReadDestination{ .space = proc.address_space, .address = buf_va };
        return @intCast(socket.readInto(count, dest, mm_usercopy.ReadDestination.deliver) catch |err| return mapError(err));
    }
    const chunk_len: usize = @intCast(@min(count, 4096));
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const n = file.read(bounce[0..chunk_len]) catch |e| return mapError(e);
    defer if (file.vnode.kind == .char_dev) std.crypto.secureZero(u8, bounce[0..n]);
    if (n > 0) {
        mm_usercopy.copyToUser(proc.address_space, buf_va, bounce[0..n]) catch |e| return mapError(e);
    }
    return @intCast(n);
}

noinline fn sysWrite(proc: *Process, fd_raw: u64, buf_va: u64, count: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    if (Socket.fromFile(file)) |socket| {
        if (socket.asDatagram() != null) return sendPacket(proc, socket, &.{.{ .iov_base = buf_va, .iov_len = count }}, .{}, 0);
    }
    if (count == 0) return 0;

    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    var total: usize = 0;
    // A stream write which made progress must not sleep again waiting for
    // window credit. Each bounce can already span several TCP segments.
    const limit: usize = @intCast(@min(count, if (file.vnode.kind == .socket) bounce.len else 16 * 1024 * 1024));

    while (total < limit) {
        const chunk = @min(bounce.len, limit - total);
        mm_usercopy.copyFromUser(proc.address_space, bounce[0..chunk], buf_va + total) catch |e| {
            return if (total > 0) @intCast(total) else mapError(e);
        };
        const n = file.write(bounce[0..chunk]) catch |e| {
            return if (total > 0) @intCast(total) else mapError(e);
        };
        total += n;
        if (n < chunk) break;
    }
    return @intCast(total);
}

const Batch = struct {
    deadline: ?u64 = null,
    result: u64 = 0,
    received: bool = false,
    stop: bool = false,
};

// Retain one open description for the entire batch. A later failure reports
// the completed prefix and leaves the failing input available for retry.
noinline fn sysVector(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    if (nr != posix.Sys.sendmmsg and nr != posix.Sys.recvmmsg) return vectorIo(proc, file, nr, args, null);
    _ = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    if (args[2] > 64) return negErrno(.EINVAL);
    const sending = nr == posix.Sys.sendmmsg;
    var batch: Batch = .{};
    if (!sending and args[4] != 0) {
        const ts = mm_usercopy.readUserValue(posix.Timespec, proc.address_space, args[4]) catch |err| return mapError(err);
        batch.deadline = time.uptimeUs() +| (ts.waitMicros() catch return negErrno(.EINVAL));
    }
    const wait_one = !sending and args[3] & posix.MSG_WAITFORONE != 0;
    var flags = if (wait_one) args[3] & ~@as(u64, posix.MSG_WAITFORONE) else args[3];
    for (0..args[2]) |index| {
        const done: i64 = @intCast(index);
        const addr = args[1] +| index * @sizeOf(posix.MMsgHdr);
        batch.result = addr +| @offsetOf(posix.MMsgHdr, "msg_len");
        batch.received = false;
        if (sending) {
            // Validate both pages of a possibly unaligned output before sending.
            for ([_]u64{ batch.result, batch.result +| 3 }) |va| {
                const pa = proc.address_space.pinUserPageForCopy(va, true) orelse return if (done > 0) done else negErrno(.EFAULT);
                _ = mm_frame.decRef(pa);
            }
        }
        const rc = vectorIo(proc, file, if (sending) posix.Sys.sendmsg else posix.Sys.recvmsg, .{ fd, addr, flags, 0, 0, 0 }, &batch);
        if (rc < 0) return if (done != 0) done else rc;
        if (sending) {
            const len: u32 = @intCast(rc);
            mm_usercopy.writeUserValue(u32, proc.address_space, batch.result, &len) catch |err| return if (done > 0) done else mapError(err);
        } else if (!batch.received) return done;
        if (batch.stop) return done + 1;
        if (wait_one) flags |= posix.MSG_DONTWAIT;
    }
    return @intCast(args[2]);
}

// A single reusable vector array bounds kernel stack use for all batch sizes.
noinline fn vectorIo(proc: *Process, file: *vfs.FileObject, nr: u64, args: [6]u64, batch: ?*Batch) i64 {
    const fd: u32 = @intCast(args[0]);
    const socket = Socket.fromFile(file);
    const message = nr == posix.Sys.sendmsg or nr == posix.Sys.recvmsg;
    const writing = nr == posix.Sys.writev or nr == posix.Sys.sendmsg;
    var msg = posix.MsgHdr{ .msg_iov = args[1], .msg_iovlen = args[2] };
    if (message) {
        if (socket == null) return negErrno(.ENOTSOCK);
        msg = mm_usercopy.readUserValue(posix.MsgHdr, proc.address_space, args[1]) catch |err| return mapError(err);
    }
    var table: [64]posix.IoVec = undefined;
    if (msg.msg_iovlen > table.len) return negErrno(if (message) .EMSGSIZE else .EINVAL);
    const vectors = table[0..msg.msg_iovlen];
    if (vectors.len != 0) {
        mm_usercopy.copyFromUser(proc.address_space, mem.sliceAsBytes(vectors), msg.msg_iov) catch |err| return mapError(err);
    } else if (!message) return 0;
    if (socket != null) {
        const flags = if (message) args[2] else 0;
        if (writing) return sendMessage(proc, socket.?, vectors, .{
            .address = msg.msg_name,
            .length = msg.msg_namelen,
            .control = msg.msg_control,
            .control_len = msg.msg_controllen,
        }, flags, batch);
        var dest = MessageDestination{
            .proc = proc,
            .vectors = vectors,
            .address = msg.msg_name,
            .name_capacity = msg.msg_namelen,
            .control = msg.msg_control,
            .control_capacity = msg.msg_controllen,
            .batch = batch,
            .message = if (message) args[1] else 0,
        };
        return dest.receive(socket.?, flags);
    }
    var total: i64 = 0;
    for (vectors) |vec| {
        if (vec.iov_len == 0) continue;
        // Do not sleep on a second pipe read after making progress.
        if (!writing and total > 0) {
            if (file.vnode.ops.poll) |ready| {
                if (ready(file.vnode, null) & posix.POLLIN == 0) break;
            }
        }
        const n = if (writing) sysWrite(proc, fd, vec.iov_base, vec.iov_len) else sysRead(proc, fd, vec.iov_base, vec.iov_len);
        if (n < 0) return if (total > 0) total else n;
        total += n;
        if (@as(u64, @intCast(n)) < vec.iov_len) break;
    }
    return total;
}

fn sysFstat(proc: *Process, fd_raw: u64, stat_va: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    const st = buildPosixStat(file.stat());
    mm_usercopy.writeUserValue(posix.Stat, proc.address_space, stat_va, &st) catch |e| return mapError(e);
    return 0;
}

fn sysFstatat(proc: *Process, dirfd_raw: u64, path_va: u64, stat_va: u64, flags: u64) i64 {
    if (flags & ~@as(u64, posix.AT_EMPTY_PATH | posix.AT_SYMLINK_NOFOLLOW) != 0) return negErrno(.EINVAL);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    const node_st = if (path.len == 0 and flags & posix.AT_EMPTY_PATH != 0) blk: {
        if (cwd) |node| break :blk node.ops.stat(node);
        break :blk vfs.statPath(null, "/") catch |e| return mapError(e);
    } else vfs.statPath(cwd, path) catch |e| return mapError(e);
    const st = buildPosixStat(node_st);
    mm_usercopy.writeUserValue(posix.Stat, proc.address_space, stat_va, &st) catch |e| return mapError(e);
    return 0;
}

fn sysClockGettime(proc: *Process, clk_id: u64, tp_va: u64) i64 {
    if (clk_id != posix.CLOCK_REALTIME and clk_id != posix.CLOCK_MONOTONIC) return negErrno(.EINVAL);
    const us = time.uptimeUs();
    const ts = posix.Timespec{
        .tv_sec = @intCast(us / 1_000_000),
        .tv_nsec = @intCast((us % 1_000_000) * 1000),
    };
    mm_usercopy.writeUserValue(posix.Timespec, proc.address_space, tp_va, &ts) catch |e| return mapError(e);
    return 0;
}

fn sysUname(proc: *Process, uts_va: u64) i64 {
    var uts: posix.UtsName = .{};
    copyZ(&uts.sysname, "Cater");
    copyZ(&uts.nodename, "cater-qemu");
    copyZ(&uts.release, "0.2.0");
    copyZ(&uts.version, "Cater Kernel");
    copyZ(&uts.machine, "riscv64");
    copyZ(&uts.domainname, "(none)");
    mm_usercopy.writeUserValue(posix.UtsName, proc.address_space, uts_va, &uts) catch |e| return mapError(e);
    return 0;
}

noinline fn sysMincore(proc: *Process, address: u64, length: u64, out: u64) i64 {
    const end = mappings.endOf(address, length) catch return negErrno(.EINVAL);
    const count = (end - address) / mm_as.page_size;
    if (out < mm_as.user_va_min or out >= mm_as.user_va_max or count > mm_as.user_va_max - out) return negErrno(.EFAULT);
    var vec: [128]u8 = undefined;
    var done: usize = 0;
    while (done < count) {
        const chunk = vec[0..@min(vec.len, count - done)];
        proc.address_space.residency(address + done * mm_as.page_size, chunk) catch return negErrno(.ENOMEM);
        mm_usercopy.copyToUser(proc.address_space, out + done, chunk) catch |e| return mapError(e);
        done += chunk.len;
    }
    return 0;
}

fn sysMsync(proc: *Process, address: u64, length: u64, flags: u64) i64 {
    proc.address_space.mapping_mutex.lock();
    defer proc.address_space.mapping_mutex.unlock();
    if (flags != posix.MS_SYNC) return negErrno(.EINVAL);
    const end = mappings.endOf(address, length) catch |err| return mapError(err);
    if (!proc.address_space.covers(address, end)) return negErrno(.ENOMEM);
    proc.file_mappings.sync(address, end) catch |e| return mapError(e);
    return 0;
}

fn sysMunmap(proc: *Process, addr_va: u64, length: u64) i64 {
    proc.address_space.mapping_mutex.lock();
    defer proc.address_space.mapping_mutex.unlock();
    if (length == 0) return negErrno(.EINVAL);
    proc.file_mappings.unmap(proc.address_space, addr_va, length) catch |e| return mapError(e);
    return 0;
}

fn pageAccess(raw: u64) error{ InvalidArgument, AccessDenied }!mm_as.Protection {
    if (raw & ~@as(u64, posix.PROT_READ | posix.PROT_WRITE | posix.PROT_EXEC) != 0) return error.InvalidArgument;
    const write = raw & posix.PROT_WRITE != 0;
    const execute = raw & posix.PROT_EXEC != 0;
    if (write and execute) return error.AccessDenied;
    return .{ .read = write or raw & posix.PROT_READ != 0, .write = write, .execute = execute };
}

fn sysMprotect(proc: *Process, address: u64, length: u64, prot: u64) i64 {
    const access = pageAccess(prot) catch |err| return mapError(err);
    if (address % mm_as.page_size != 0) return negErrno(.EINVAL);
    if (length == 0) return 0;
    const end = mappings.endOf(address, length) catch return negErrno(.ENOMEM);
    proc.address_space.protect(address, end, access) catch |err| switch (err) {
        error.NotMapped => return negErrno(.ENOMEM),
        else => return mapError(err),
    };
    return 0;
}

fn sysMmap(
    proc: *Process,
    addr_hint: u64,
    length: u64,
    prot: u64,
    flags: u64,
    fd_raw: u64,
    offset: u64,
) i64 {
    if (length == 0 or length > mm_as.user_va_max) return negErrno(.EINVAL);
    proc.address_space.mapping_mutex.lock();
    defer proc.address_space.mapping_mutex.unlock();
    const access = pageAccess(prot) catch |err| return mapError(err);
    const sharing = flags & (posix.MAP_SHARED | posix.MAP_PRIVATE);
    if (sharing != posix.MAP_SHARED and sharing != posix.MAP_PRIVATE) return negErrno(.EINVAL);
    const shared = sharing == posix.MAP_SHARED;
    if (flags & ~@as(u64, posix.MAP_SHARED | posix.MAP_PRIVATE | posix.MAP_FIXED | posix.MAP_ANONYMOUS) != 0)
        return negErrno(.EINVAL);
    const fixed: ?u64 = if (flags & posix.MAP_FIXED != 0) addr_hint else null;
    if (fixed) |base| {
        const end = mappings.endOf(base, length) catch |e| return mapError(e);
        if (proc.file_mappings.overlaps(base, end)) return negErrno(.EBUSY);
    }
    if (flags & posix.MAP_ANONYMOUS != 0) {
        const va = proc.address_space.mapAnonymous(fixed, length, access, shared) catch |e| return mapError(e);
        return @intCast(va);
    }

    if (offset % mm_as.page_size != 0 or offset > std.math.maxInt(i64)) return negErrno(.EINVAL);
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (file.vnode.kind != .file) return negErrno(.ENODEV);
    const mode = file.flags & posix.O_ACCMODE;
    if (mode != posix.O_RDONLY and mode != posix.O_RDWR) return negErrno(.EACCES);
    if (shared) {
        if (fixed != null or prot == posix.PROT_NONE) return negErrno(.EINVAL);
        if (access.execute or (access.write and mode != posix.O_RDWR)) return negErrno(.EACCES);
        const va = proc.file_mappings.map(proc.address_space, file.vnode, offset, length, access.write) catch |e| return mapError(e);
        return @intCast(va);
    }
    const vmo = file.snapshot(offset, mem.alignForward(u64, length, mm_as.page_size)) catch |e| return mapError(e);
    defer if (vmo) |object| object.release();
    const va = proc.address_space.mapSnapshot(vmo, fixed, length, access) catch |e| return mapError(e);
    return @intCast(va);
}

fn sysClone(proc: *Process, frame: *const hal.Trap.TrapFrame) i64 {
    const child_pid = proc_mod.forkCow(proc, frame) catch |e| return mapError(e);
    return @intCast(child_pid);
}

noinline fn sysExecve(
    proc: *Process,
    frame: *hal.Trap.TrapFrame,
    path_va: u64,
    argv_va: u64,
    envp_va: u64,
) ?i64 {
    const gpa = mm_slab.allocator();
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);

    var argv_list: std.ArrayList([]u8) = .empty;
    defer {
        for (argv_list.items) |s| gpa.free(s);
        argv_list.deinit(gpa);
    }
    var envp_list: std.ArrayList([]u8) = .empty;
    defer {
        for (envp_list.items) |s| gpa.free(s);
        envp_list.deinit(gpa);
    }

    copyUserStringArray(gpa, proc.address_space, argv_va, &argv_list) catch |e| return mapError(e);
    copyUserStringArray(gpa, proc.address_space, envp_va, &envp_list) catch |e| return mapError(e);

    var argv_slices: [32][]const u8 = undefined;
    for (argv_list.items, 0..) |s, i| argv_slices[i] = s;
    var envp_slices: [32][]const u8 = undefined;
    for (envp_list.items, 0..) |s, i| envp_slices[i] = s;

    proc_mod.execveFromVfs(
        proc,
        path,
        argv_slices[0..argv_list.items.len],
        envp_slices[0..envp_list.items.len],
        frame,
    ) catch |e| return mapError(e);

    // Return `null` so the dispatcher does not clobber `a0` in the brand-new TrapFrame.
    return null;
}

fn sysWait4(proc: *Process, pid_raw: u64, wstatus_va: u64, options_raw: u64) i64 {
    const target_pid: i32 = @truncate(@as(i64, @bitCast(pid_raw)));
    if (options_raw & ~@as(u64, posix.WNOHANG | posix.WUNTRACED | posix.WCONTINUED) != 0) return negErrno(.EINVAL);
    const res = proc_mod.wait4(proc, target_pid, @intCast(options_raw)) catch |e| return mapError(e);

    if (res.pid != 0 and wstatus_va != 0) {
        mm_usercopy.writeUserValue(i32, proc.address_space, wstatus_va, &res.wstatus) catch |e| return mapError(e);
    }
    return @intCast(res.pid);
}

/// Copies a NULL-terminated array of user C-strings (up to 32 items) into kernel heap slices.
pub fn copyUserStringArray(
    allocator: mem.Allocator,
    as: *mm_as.AddressSpace,
    vec_va: u64,
    out: *std.ArrayList([]u8),
) !void {
    if (vec_va == 0) return;
    var tmp: [256]u8 = undefined;
    // Fetch the terminator as well. Silently truncating an argument list can
    // change the meaning of a command even if the executable itself is valid.
    for (0..33) |i| {
        const ptr_va = vec_va +| i * @sizeOf(u64);
        const str_va = try mm_usercopy.readUserValue(u64, as, ptr_va);
        if (str_va == 0) break;
        if (i == 32) return error.TooManyArguments;
        const s = mm_usercopy.copyStringFromUser(as, str_va, &tmp) catch |err| switch (err) {
            error.NameTooLong => return error.TooManyArguments,
            else => return err,
        };
        const duped = try allocator.dupe(u8, s);
        errdefer allocator.free(duped);
        try out.append(allocator, duped);
    }
}

fn buildPosixStat(st: vfs.NodeStat) posix.Stat {
    const type_bits: u32 = switch (st.kind) {
        .file => posix.S_IFREG,
        .directory => posix.S_IFDIR,
        .char_dev => posix.S_IFCHR,
        .fifo => posix.S_IFIFO,
        .socket => posix.S_IFSOCK,
    };
    return .{
        .st_ino = st.ino,
        .st_mode = type_bits | (st.mode & 0o7777),
        .st_size = @intCast(st.size),
        .st_blocks = @intCast((st.size + 511) / 512),
    };
}

fn castFd(raw: u64) ?u32 {
    const signed: i64 = @bitCast(raw);
    if (signed < 0 or signed >= fd_table_mod.max_fds) return null;
    return @intCast(signed);
}

fn copyZ(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}
