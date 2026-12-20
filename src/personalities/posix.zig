//! Layer 4 Linux RISC-V 64 POSIX Syscall Personality (`posix_linux`).
//!
//! Implements upstream Linux `asm-generic/unistd.h` syscalls on top of Cater's
//! Layer 2/3 primitives (`mm.usercopy`, `mm.AddressSpace`, `subsystems.vfs`,
//! `subsystems.proc`). Never dereferences raw user pointers: all user memory
//! transfers pass through permanent `SUM=0` `mm.usercopy`.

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
const Socket = @import("../subsystems/net/socket.zig").Socket;
const Datagram = @import("../subsystems/net/mod.zig").Datagram;
const Address = @import("../subsystems/net/udp.zig").Address;
const max_payload = @import("../abi/native.zig").udp_max_payload;
const proc_mod = @import("../subsystems/proc/process.zig");
const fd_table_mod = @import("../subsystems/proc/fd_table.zig");
const posix = @import("../abi/posix.zig");

const Process = proc_mod.Process;
const Errno = posix.Errno;
const negErrno = posix.negErrno;

/// Dispatches a Linux RISC-V 64 POSIX syscall.
///
/// Returns `null` when `execve` has already replaced the entire `TrapFrame`,
/// or a signed syscall return value to place in `a0`.
/// Separate stack frames keep the 4 KiB scratch buffers of unrelated calls
/// out of the common dispatch path. IRQs can nest on the 16 KiB thread stack.
pub noinline fn dispatch(proc: *Process, frame: *hal.Trap.TrapFrame, nr: u64, args: [6]u64) ?i64 {
    return switch (nr) {
        posix.Sys.fcntl => sysFcntl(proc, args[0], args[1], args[2]),
        posix.Sys.ppoll => sysPpoll(proc, args),
        posix.Sys.socket => sysSocket(proc, args[0], args[1], args[2]),
        posix.Sys.getsockname, posix.Sys.getpeername, posix.Sys.getsockopt, posix.Sys.setsockopt => sysSocketInfo(proc, nr, args),
        posix.Sys.bind, posix.Sys.listen, posix.Sys.accept, posix.Sys.accept4 => sysServer(proc, nr, args),
        posix.Sys.sendto, posix.Sys.recvfrom => sysDatagram(proc, nr, args),
        posix.Sys.connect => sysConnect(proc, args[0], args[1], args[2]),
        posix.Sys.shutdown => sysShutdown(proc, args[0], args[1]),
        posix.Sys.getcwd => sysGetcwd(proc, args[0], args[1]),
        posix.Sys.dup => sysDup(proc, args[0]),
        posix.Sys.dup3 => sysDup3(proc, args[0], args[1], args[2]),
        posix.Sys.mkdirat => sysMkdirat(proc, args[0], args[1], args[2]),
        posix.Sys.unlinkat => sysUnlinkat(proc, args[0], args[1], args[2]),
        posix.Sys.chdir => sysChdir(proc, args[0]),
        posix.Sys.openat => sysOpenat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.close => sysClose(proc, args[0]),
        posix.Sys.pipe2 => sysPipe2(proc, args[0], args[1]),
        posix.Sys.getdents64 => sysGetdents64(proc, args[0], args[1], args[2]),
        posix.Sys.lseek => sysLseek(proc, args[0], args[1], args[2]),
        posix.Sys.read => sysRead(proc, args[0], args[1], args[2]),
        posix.Sys.write => sysWrite(proc, args[0], args[1], args[2]),
        posix.Sys.writev => sysWritev(proc, args[0], args[1], args[2]),
        posix.Sys.fstatat => sysFstatat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.fstat => sysFstat(proc, args[0], args[1]),
        posix.Sys.exit, posix.Sys.exit_group => {
            const code: i32 = @truncate(@as(i64, @bitCast(args[0])));
            proc_mod.exitCurrent(code);
        },
        posix.Sys.set_tid_address => @intCast(scheduler.currentThread().tid),
        posix.Sys.nanosleep => sysNanosleep(proc, args[0]),
        posix.Sys.clock_gettime => sysClockGettime(proc, args[0], args[1]),
        posix.Sys.sched_yield => blk: {
            scheduler.yield();
            break :blk 0;
        },
        posix.Sys.uname => sysUname(proc, args[0]),
        posix.Sys.getpid => @intCast(proc.pid),
        posix.Sys.getppid => @intCast(proc.ppid),
        posix.Sys.gettid => @intCast(scheduler.currentThread().tid),
        posix.Sys.brk => @intCast(proc.address_space.sysBrk(args[0])),
        posix.Sys.munmap => sysMunmap(proc, args[0], args[1]),
        posix.Sys.clone => sysClone(proc, frame),
        posix.Sys.execve => sysExecve(proc, frame, args[0], args[1], args[2]),
        posix.Sys.mmap => sysMmap(proc, args[0], args[1], args[2], args[3], args[4], args[5]),
        posix.Sys.wait4 => sysWait4(proc, args[0], args[1], args[2]),
        else => negErrno(.ENOSYS),
    };
}

fn mapError(err: anyerror) i64 {
    return switch (err) {
        error.BadUserPointer => negErrno(.EFAULT),
        error.NameTooLong => negErrno(.ENAMETOOLONG),
        error.NotFound => negErrno(.ENOENT),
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
        error.InvalidElf, error.UnsupportedArch, error.WxViolation, error.SegmentOutOfBounds => negErrno(.ENOEXEC),
        else => negErrno(.EINVAL),
    };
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
    const node = file.vnode;
    const fixed = file.flags & (posix.O_ACCMODE | posix.O_APPEND | posix.O_DIRECTORY);
    const mode = if (node.ops.nonblocking) |get| get(node) else null;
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

fn pollOne(proc: *Process, entry: posix.PollFd) u16 {
    if (entry.fd < 0) return 0;
    const file = proc.fd_table.getRetained(@intCast(entry.fd)) catch return posix.POLLNVAL;
    defer file.release();
    const node = file.vnode;
    const ready = if (node.ops.poll) |snapshot| snapshot(node) else posix.POLLIN | posix.POLLOUT;
    return entry.result(ready);
}

// Bound stack use to one 512-byte array. Snapshot input once and never hold
// a descriptor reference or a driver lock over usercopy or a scheduler sleep.
noinline fn sysPpoll(proc: *Process, args: [6]u64) i64 {
    if (args[1] > fd_table_mod.max_fds) return negErrno(.EINVAL);
    if (args[3] != 0) return negErrno(.EOPNOTSUPP);
    const space = proc.address_space;
    const deadline = if (args[2] != 0) blk: {
        const ts = mm_usercopy.readUserValue(posix.Timespec, space, args[2]) catch |err| return mapError(err);
        break :blk time.uptimeUs() +| (ts.waitMicros() catch return negErrno(.EINVAL));
    } else std.math.maxInt(u64);
    var storage: [fd_table_mod.max_fds]posix.PollFd = undefined;
    const entries = storage[0..args[1]];
    if (entries.len != 0) mm_usercopy.copyFromUser(space, mem.sliceAsBytes(entries), args[0]) catch |err| return mapError(err);
    var count: i64 = 0;
    while (true) {
        for (entries) |*entry| {
            entry.revents = pollOne(proc, entry.*);
            count += @intFromBool(entry.revents != 0);
        }
        if (count != 0 or time.uptimeUs() >= deadline) break;
        scheduler.sleepMs(1);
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

const DatagramDestination = struct {
    proc: *Process,
    buf: u64,
    capacity: usize,
    address: u64 = 0,
    address_len: u64 = 0,

    fn deliver(self: DatagramDestination, source: Address, bytes: []const u8) !void {
        const size = @min(bytes.len, self.capacity);
        if (size != 0) try mm_usercopy.copyToUser(self.proc.address_space, self.buf, bytes[0..size]);
        if (self.address != 0) try writeAddress(self.proc, self.address, self.address_len, source);
    }

    fn receive(self: DatagramDestination, socket: *Datagram, flags: u64, wait_us: u64) i64 {
        const supported: u64 = posix.MSG_PEEK | posix.MSG_TRUNC | posix.MSG_DONTWAIT;
        if (flags & ~supported != 0) return negErrno(.EOPNOTSUPP);
        const size = socket.receive(flags & posix.MSG_PEEK != 0, flags & posix.MSG_DONTWAIT != 0, wait_us, self, deliver) catch |err| return mapError(err);
        return @intCast(if (flags & posix.MSG_TRUNC != 0) size else @min(size, self.capacity));
    }
};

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

noinline fn sysDatagram(proc: *Process, nr: u64, args: [6]u64) i64 {
    const fd = castFd(args[0]) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    const d = socket.asDatagram() orelse return negErrno(.EOPNOTSUPP);
    switch (nr) {
        posix.Sys.sendto => {
            if (args[3] & ~@as(u64, posix.MSG_DONTWAIT) != 0) return negErrno(.EOPNOTSUPP);
            if (args[2] > max_payload) return negErrno(.EMSGSIZE);
            const peer = if (args[4] == 0) null else readAddress(proc, args[4], args[5]) catch |err| return mapError(err);
            var payload: [max_payload]u8 = undefined;
            const bytes = payload[0..args[2]];
            if (bytes.len != 0) mm_usercopy.copyFromUser(proc.address_space, bytes, args[1]) catch |err| return mapError(err);
            d.send(peer, bytes, socket.nonblocking.load(.monotonic) or args[3] & posix.MSG_DONTWAIT != 0) catch |err| return mapError(err);
            return @intCast(bytes.len);
        },
        posix.Sys.recvfrom => {
            const dest = DatagramDestination{ .proc = proc, .buf = args[1], .capacity = args[2], .address = args[4], .address_len = args[5] };
            return dest.receive(d, args[3] | (if (socket.nonblocking.load(.monotonic)) posix.MSG_DONTWAIT else 0), socket.receive_timeout.load(.monotonic));
        },
        else => unreachable,
    }
}

fn sysShutdown(proc: *Process, fd_raw: u64, how: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    const socket = Socket.fromFile(file) orelse return negErrno(.ENOTSOCK);
    socket.shutdown(how) catch |err| return mapError(err);
    return 0;
}

fn sysGetcwd(proc: *Process, buf_va: u64, size: u64) i64 {
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    const need = cwd.len + 1;
    if (size < need) return negErrno(.ERANGE);

    var out: [257]u8 = undefined;
    @memcpy(out[0..cwd.len], cwd);
    out[cwd.len] = 0;
    mm_usercopy.copyToUser(proc.address_space, buf_va, out[0..need]) catch |e| return mapError(e);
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

fn sysMkdirat(proc: *Process, dirfd_raw: u64, path_va: u64, mode: u64) i64 {
    if (!isSupportedDirFd(dirfd_raw)) return negErrno(.EBADF);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    vfs.mkdir(cwd, path, @truncate(mode)) catch |e| return mapError(e);
    return 0;
}

fn sysUnlinkat(proc: *Process, dirfd_raw: u64, path_va: u64, flags: u64) i64 {
    if (!isSupportedDirFd(dirfd_raw)) return negErrno(.EBADF);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    const is_dir = (flags & posix.AT_REMOVEDIR) != 0;
    vfs.unlink(cwd, path, is_dir) catch |e| return mapError(e);
    return 0;
}

fn sysChdir(proc: *Process, path_va: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    var canon_buf: [256]u8 = undefined;
    const canon = vfs.normalizePath(cwd, path, &canon_buf) catch |e| return mapError(e);
    const st = vfs.statPath("/", canon) catch |e| return mapError(e);
    if (st.kind != .directory) return negErrno(.ENOTDIR);
    proc.setCwd(canon);
    return 0;
}

fn sysOpenat(proc: *Process, dirfd_raw: u64, path_va: u64, flags_raw: u64, mode_raw: u64) i64 {
    if (!isSupportedDirFd(dirfd_raw)) return negErrno(.EBADF);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    const flags: u32 = @truncate(flags_raw);
    const mode: u32 = @truncate(mode_raw);

    const file = vfs.open(cwd, path, flags, mode) catch |e| return mapError(e);
    defer file.release();

    const fd = proc.fd_table.allocFd(file, 0, (flags & posix.O_CLOEXEC) != 0) catch |e| return mapError(e);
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

    var kbuf: [4096]u8 = undefined;
    var pos: usize = 0;

    while (true) {
        const prev_cursor = file.dir_cursor.load(.acquire);
        const maybe_ent = file.nextDirEntry() catch |e| return mapError(e);
        const ent = maybe_ent orelse break;

        const name_slice = ent.name();
        const raw_len = @sizeOf(posix.Dirent64Header) + name_slice.len + 1;
        const rec_len = (raw_len + 7) & ~@as(usize, 7);
        if (pos + rec_len > max_bytes) {
            // Rewind cursor so the caller receives this entry on its next `getdents64` call.
            file.dir_cursor.store(prev_cursor, .release);
            // A long name that cannot fit even once must not look like EOF.
            if (pos == 0) return negErrno(.EINVAL);
            break;
        }

        const hdr = posix.Dirent64Header{
            .d_ino = ent.ino,
            .d_off = @intCast(prev_cursor + 1),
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
    }

    if (pos > 0) {
        mm_usercopy.copyToUser(proc.address_space, dirp_va, kbuf[0..pos]) catch |e| return mapError(e);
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
        if (socket.asDatagram()) |d| {
            const dest = DatagramDestination{ .proc = proc, .buf = buf_va, .capacity = count };
            return dest.receive(d, if (socket.nonblocking.load(.monotonic)) posix.MSG_DONTWAIT else 0, socket.receive_timeout.load(.monotonic));
        }
        // A usercopy fault must leave the receive cursor unchanged.
        const dest = mm_usercopy.ReadDestination{ .space = proc.address_space, .address = buf_va };
        return @intCast(socket.readInto(count, dest, mm_usercopy.ReadDestination.deliver) catch |err| return mapError(err));
    }
    const chunk_len: usize = @intCast(@min(count, 4096));
    var bounce: [4096]u8 = undefined;
    const n = file.read(bounce[0..chunk_len]) catch |e| return mapError(e);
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
        if (socket.asDatagram() != null) return sysDatagram(proc, posix.Sys.sendto, .{ fd_raw, buf_va, count, 0, 0, 0 });
    }
    if (count == 0) return 0;

    var bounce: [4096]u8 = undefined;
    var total: usize = 0;
    const limit: usize = @intCast(@min(count, 16 * 1024 * 1024));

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

fn sysWritev(proc: *Process, fd_raw: u64, iov_va: u64, iov_cnt_raw: u64) i64 {
    const iov_cnt: usize = @intCast(@min(iov_cnt_raw, 64));
    var total: i64 = 0;
    for (0..iov_cnt) |i| {
        const elem_va = iov_va + @as(u64, i) * @sizeOf(posix.IoVec);
        const vec = mm_usercopy.readUserValue(posix.IoVec, proc.address_space, elem_va) catch |e| {
            return if (total > 0) total else mapError(e);
        };
        if (vec.iov_len == 0) continue;
        const n = sysWrite(proc, fd_raw, vec.iov_base, vec.iov_len);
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

fn sysFstatat(proc: *Process, dirfd_raw: u64, path_va: u64, stat_va: u64, _: u64) i64 {
    if (!isSupportedDirFd(dirfd_raw)) return negErrno(.EBADF);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.address_space, path_va, &path_buf) catch |e| return mapError(e);
    var cwd_buf: [256]u8 = undefined;
    const cwd = proc.getCwd(&cwd_buf);
    const node_st = vfs.statPath(cwd, path) catch |e| return mapError(e);
    const st = buildPosixStat(node_st);
    mm_usercopy.writeUserValue(posix.Stat, proc.address_space, stat_va, &st) catch |e| return mapError(e);
    return 0;
}

fn sysNanosleep(proc: *Process, req_va: u64) i64 {
    const ts = mm_usercopy.readUserValue(posix.Timespec, proc.address_space, req_va) catch |e| return mapError(e);
    if (ts.tv_sec < 0 or ts.tv_nsec < 0 or ts.tv_nsec >= 1_000_000_000) return negErrno(.EINVAL);
    const ms: u64 = @as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000;
    if (ms > 0) {
        scheduler.sleepMs(ms);
    } else {
        scheduler.yield();
    }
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

fn sysMunmap(proc: *Process, addr_va: u64, length: u64) i64 {
    if (length == 0) return negErrno(.EINVAL);
    proc.address_space.unmapRange(addr_va, @intCast(length)) catch |e| return mapError(e);
    return 0;
}

fn sysMmap(
    proc: *Process,
    addr_hint: u64,
    length_raw: u64,
    prot_raw: u64,
    flags_raw: u64,
    fd_raw: u64,
    offset_raw: u64,
) i64 {
    if (length_raw == 0) return negErrno(.EINVAL);
    const length: usize = @intCast(length_raw);
    const prot: u32 = @truncate(prot_raw);
    const flags: u32 = @truncate(flags_raw);

    const is_r = (prot & posix.PROT_READ) != 0;
    const is_w = (prot & posix.PROT_WRITE) != 0;
    const is_x = (prot & posix.PROT_EXEC) != 0;
    if (is_w and is_x) return negErrno(.EACCES); // Strict W^X enforcement

    if ((flags & posix.MAP_ANONYMOUS) != 0) {
        const fixed = (flags & posix.MAP_FIXED) != 0;
        const va = proc.address_space.mapAnonymous(addr_hint, length, is_r, is_w, is_x, fixed) catch |e|
            return mapError(e);
        return @intCast(va);
    }

    if (offset_raw != 0) return negErrno(.EINVAL);
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    if (Socket.fromFile(file) != null) return negErrno(.ENODEV);
    const vmo = file.asVmo() catch |e| return mapError(e);
    defer vmo.release();

    const shared = (flags & posix.MAP_SHARED) != 0;
    const va = proc.address_space.mapVmo(vmo, length, is_r, is_w, is_x, shared) catch |e| return mapError(e);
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
    const no_hang = (options_raw & posix.WNOHANG) != 0;
    const res = proc_mod.wait4(proc, target_pid, no_hang) catch |e| return mapError(e);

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
    for (0..32) |i| {
        const ptr_va = vec_va + @as(u64, i) * @sizeOf(u64);
        const str_va = try mm_usercopy.readUserValue(u64, as, ptr_va);
        if (str_va == 0) break;
        const s = try mm_usercopy.copyStringFromUser(as, str_va, &tmp);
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

fn isSupportedDirFd(raw: u64) bool {
    const signed: i32 = @truncate(@as(i64, @bitCast(raw)));
    return signed == posix.AT_FDCWD;
}

fn copyZ(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}
