//! Layer 4 Linux 64-bit POSIX Syscall Personality (`posix_linux`).
//!
//! Implements upstream Linux syscalls on top of Cater's
//! Layer 2/3 primitives (`mm.usercopy`, `mm.AddressSpace`, `subsystems.vfs`,
//! `subsystems.proc`). Never dereferences raw user pointers: all user memory
//! transfers pass through the HHDM `mm.usercopy` API.

const std = @import("std");
const mem = std.mem;
const hal = @import("../../hal/hal.zig");
const mm_slab = @import("../../memory/slab.zig");
const mm_frame = @import("../../memory/frame.zig");
const mm_as = @import("../../memory/address_space.zig");
const mm_usercopy = @import("../../memory/usercopy.zig");
const scheduler = @import("../../core/sched/scheduler.zig");
const devfs = @import("../../fs/devfs.zig");
const vfs = @import("../../fs/vfs/mod.zig");
const entropy = @import("../../drivers/entropy/service.zig");
const messages = @import("messages.zig");
const sockets = @import("sockets.zig");
const common = @import("common.zig");
const mapError = common.mapError;
const castFd = common.castFd;
const mappings = @import("../../process/file_mappings.zig");
const proc_mod = @import("../../process/process.zig");
const fd_table_mod = @import("../../process/fd_table.zig");
const posix = @import("cater_abi").posix;
const signals = @import("signals.zig");
const threads = @import("threads.zig");
const scheduling = @import("scheduling.zig");

const Process = proc_mod.Process;
const negErrno = posix.negErrno;

/// Dispatches a Linux 64-bit POSIX syscall.
///
/// Returns `null` when `execve` has already replaced the entire `TrapFrame`,
/// or a signed syscall return value for the HAL.
/// A thread-owned scratch page leaves room on the guarded kernel stack
/// for filesystem calls interrupted by timer traps.
pub noinline fn dispatch(proc: *Process, frame: *hal.Trap.TrapFrame, call: @import("cater_abi").linux_call.Call) ?i64 {
    const args = call.args;
    const nr = call.nr;
    switch (call.format) {
        .common => {},
        .invalid => return negErrno(.EINVAL),
        .poll, .select => return @import("multiplex.zig").legacy(proc, call),
        .access => return @import("file_metadata.zig").access(proc, args[0], args[1]) catch |err| mapError(err),
        .dup_same => {
            const fd = castFd(args[0]) orelse return negErrno(.EBADF);
            const file = proc.fd_table.getRetained(fd) catch return negErrno(.EBADF);
            file.release();
            return fd;
        },
        .set_thread_pointer => {
            if (!@hasDecl(hal.Trap, "setThreadPointer")) return negErrno(.ENOSYS);
            if (args[1] >= mm_as.user_va_max) return negErrno(.EPERM);
            hal.Trap.setThreadPointer(frame, args[1]);
            return 0;
        },
        .get_thread_pointer => {
            if (!@hasDecl(hal.Trap, "threadPointer")) return negErrno(.ENOSYS);
            const value = hal.Trap.threadPointer(frame);
            mm_usercopy.writeUserValue(u64, proc.image.space, args[1], &value) catch return negErrno(.EFAULT);
            return 0;
        },
        .time => {
            const seconds: i64 = @intCast(@import("../../core/time.zig").realtimeUs() / 1_000_000);
            if (args[0] != 0) mm_usercopy.writeUserValue(i64, proc.image.space, args[0], &seconds) catch return negErrno(.EFAULT);
            return seconds;
        },
    }
    return switch (nr) {
        posix.Sys.fcntl => sysFcntl(proc, args[0], args[1], args[2]),
        posix.Sys.flock => @import("file_locks.zig").flock(proc, args[0], @truncate(args[1])) catch |err| return mapError(err),
        // Linux consumes an unsigned int request. Musl can sign-extend bit 31.
        posix.Sys.ioctl => sysIoctl(proc, args[0], @truncate(args[1]), args[2]),
        posix.Sys.sendfile, posix.Sys.copy_file_range, posix.Sys.splice, posix.Sys.vmsplice, posix.Sys.tee => @import("transfers.zig").dispatch(proc, nr, args),
        posix.Sys.kill,
        posix.Sys.tkill,
        posix.Sys.tgkill,
        posix.Sys.sigaltstack,
        posix.Sys.rt_sigsuspend,
        posix.Sys.rt_sigaction,
        posix.Sys.rt_sigprocmask,
        posix.Sys.rt_sigpending,
        posix.Sys.rt_sigtimedwait,
        posix.Sys.rt_sigqueueinfo,
        posix.Sys.rt_sigreturn,
        posix.Sys.rt_tgsigqueueinfo,
        => signals.dispatch(proc, frame, nr, args),
        posix.Sys.ppoll, posix.Sys.pselect6 => @import("multiplex.zig").dispatch(proc, nr, args),
        posix.Sys.syslog, posix.Sys.inotify_init1, posix.Sys.inotify_add_watch, posix.Sys.inotify_rm_watch, posix.Sys.signalfd4, posix.Sys.epoll_create1, posix.Sys.epoll_ctl, posix.Sys.epoll_pwait, posix.Sys.epoll_pwait2, posix.Sys.eventfd2, posix.Sys.timerfd_create, posix.Sys.timerfd_settime, posix.Sys.timerfd_gettime => @import("events.zig").dispatch(proc, nr, args),
        posix.Sys.socket,
        posix.Sys.socketpair,
        posix.Sys.getsockname,
        posix.Sys.getpeername,
        posix.Sys.getsockopt,
        posix.Sys.setsockopt,
        posix.Sys.bind,
        posix.Sys.listen,
        posix.Sys.accept,
        posix.Sys.accept4,
        posix.Sys.connect,
        posix.Sys.shutdown,
        => sockets.dispatch(proc, nr, args),
        posix.Sys.getcwd => sysGetcwd(proc, args[0], args[1]),
        posix.Sys.dup => sysDup(proc, args[0]),
        posix.Sys.dup3 => sysDup3(proc, args[0], args[1], args[2]),
        posix.Sys.mkdirat => sysMkdirat(proc, args[0], args[1], args[2]),
        posix.Sys.renameat => if (posix.Sys.has_renameat)
            sysRenameat2(proc, .{ args[0], args[1], args[2], args[3], 0, 0 })
        else
            negErrno(.ENOSYS),
        posix.Sys.renameat2 => sysRenameat2(proc, args),
        posix.Sys.truncate, posix.Sys.ftruncate => sysResize(proc, nr, args[0], args[1]),
        posix.Sys.fsync, posix.Sys.fdatasync => sysFsync(proc, args[0]),
        posix.Sys.fchmod, posix.Sys.fchmodat, posix.Sys.fchmodat2, posix.Sys.faccessat, posix.Sys.faccessat2, posix.Sys.linkat, posix.Sys.symlinkat => @import("file_metadata.zig").operations(proc, nr, args) catch |e| return if (e == error.NotSupported) negErrno(.EOPNOTSUPP) else mapError(e),
        posix.Sys.unlinkat => sysUnlinkat(proc, args[0], args[1], args[2]),
        posix.Sys.fchdir => sysFchdir(proc, args[0]),
        posix.Sys.chdir => sysChdir(proc, args[0]),
        posix.Sys.openat => sysOpenat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.close => sysClose(proc, args[0]),
        posix.Sys.pipe2 => sysPipe2(proc, args[0], args[1]),
        posix.Sys.getdents64 => sysGetdents64(proc, args[0], args[1], args[2]),
        posix.Sys.lseek => sysLseek(proc, args[0], args[1], args[2]),
        posix.Sys.getrandom => sysGetrandom(proc, args[0], args[1], args[2]),
        posix.Sys.read,
        posix.Sys.write,
        posix.Sys.pread64,
        posix.Sys.pwrite64,
        posix.Sys.preadv,
        posix.Sys.pwritev,
        posix.Sys.preadv2,
        posix.Sys.pwritev2,
        posix.Sys.readv,
        posix.Sys.writev,
        posix.Sys.sendto,
        posix.Sys.recvfrom,
        posix.Sys.sendmsg,
        posix.Sys.recvmsg,
        posix.Sys.sendmmsg,
        posix.Sys.recvmmsg,
        => messages.dispatch(proc, nr, args),
        posix.Sys.readlinkat => sysReadlinkat(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.fstatat, posix.Sys.fstat, posix.Sys.statx, posix.Sys.utimensat => @import("file_metadata.zig").dispatch(proc, nr, args) catch |e| mapError(e),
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
        posix.Sys.futex_waitv => threads.waitVector(proc, args) catch |err| return mapError(err),
        posix.Sys.futex => threads.operate(proc, args) catch |err| return mapError(err),
        posix.Sys.set_robust_list, posix.Sys.get_robust_list, posix.Sys.getcpu, posix.Sys.sched_setaffinity, posix.Sys.sched_getaffinity => threads.query(proc, nr, args) catch |err| return mapError(err),
        posix.Sys.getitimer,
        posix.Sys.setitimer,
        posix.Sys.timer_create,
        posix.Sys.timer_gettime,
        posix.Sys.timer_getoverrun,
        posix.Sys.timer_settime,
        posix.Sys.timer_delete,
        => @import("timers.zig").dispatch(proc, nr, args) catch |err| return mapError(err),
        posix.Sys.nanosleep => signals.sleep(proc, posix.CLOCK_MONOTONIC, 0, args[0], args[1]),
        posix.Sys.clock_nanosleep => signals.sleep(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.sched_setparam,
        posix.Sys.sched_setscheduler,
        posix.Sys.sched_getscheduler,
        posix.Sys.sched_getparam,
        posix.Sys.sched_get_priority_max,
        posix.Sys.sched_get_priority_min,
        posix.Sys.sched_rr_get_interval,
        posix.Sys.setpriority,
        posix.Sys.getpriority,
        posix.Sys.sched_setattr,
        posix.Sys.sched_getattr,
        => scheduling.dispatch(proc, nr, args),
        posix.Sys.sched_yield => blk: {
            scheduler.yield();
            break :blk 0;
        },
        posix.Sys.uname => sysUname(proc, args[0]),
        posix.Sys.sysinfo => sysInfo(proc, args[0]),
        posix.Sys.umask => proc.creation_mask.swap(@intCast(args[0] & 0o777), .monotonic),
        // Cater has one identity. Keep stat, auxv and the direct queries in sync.
        posix.Sys.getuid, posix.Sys.geteuid, posix.Sys.getgid, posix.Sys.getegid => 0,
        posix.Sys.getpid => proc.pid,
        posix.Sys.gettid => proc_mod.currentTask().tid,
        posix.Sys.getppid => @intCast(proc_mod.parentId(proc)),
        posix.Sys.brk => @intCast(proc.image.space.sysBrk(args[0], proc.limits.memory())),
        posix.Sys.mincore => sysMincore(proc, args[0], args[1], args[2]),
        posix.Sys.msync => sysMsync(proc, args[0], args[1], args[2]),
        posix.Sys.munmap => sysMunmap(proc, args[0], args[1]),
        posix.Sys.mprotect => sysMprotect(proc, args[0], args[1], args[2]),
        posix.Sys.clone, posix.Sys.clone3 => threads.create(proc, frame, nr, args) catch |err| return mapError(err),
        posix.Sys.execve => sysExecve(proc, frame, args[0], args[1], args[2]),
        posix.Sys.mmap => sysMmap(proc, args[0], args[1], args[2], args[3], args[4], args[5]),
        posix.Sys.getrlimit, posix.Sys.setrlimit, posix.Sys.prlimit64 => @import("limits.zig").dispatch(proc, nr, args),
        posix.Sys.getpgid,
        posix.Sys.getsid,
        posix.Sys.setpgid,
        posix.Sys.setsid,
        posix.Sys.wait4,
        posix.Sys.waitid,
        posix.Sys.gettimeofday,
        posix.Sys.clock_gettime,
        posix.Sys.clock_getres,
        posix.Sys.times,
        posix.Sys.getrusage,
        => @import("processes.zig").dispatch(proc, nr, args) catch |err| return mapError(err),
        else => negErrno(.ENOSYS),
    };
}

fn sysIoctl(proc: *Process, raw: u64, request: u32, arg: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (request == posix.tty.FIONREAD) {
        if (@import("../../fs/events/notify.zig").Instance.fromNode(file.vnode)) |queue| {
            const available: i32 = @intCast(queue.available());
            mm_usercopy.writeUserValue(i32, proc.image.space, arg, &available) catch |e| return mapError(e);
            return 0;
        }
    }
    if (file.vnode.kind == .fifo and request == posix.tty.FIONREAD) {
        const available: i32 = @intCast(file.stat().size);
        mm_usercopy.writeUserValue(i32, proc.image.space, arg, &available) catch |e| return mapError(e);
        return 0;
    }
    if (@import("../../net/socket/mod.zig").Socket.fromFile(file) != null)
        return @import("interfaces.zig").ioctl(proc, request, arg);
    if (devfs.isRtc(file.vnode)) {
        if (request != posix.RTC_RD_TIME) return negErrno(.ENOTTY);
        const ns = @import("../../drivers/system/clock.zig").sample() orelse return negErrno(.ENODEV);
        const record = posix.RtcTime.fromNs(ns);
        mm_usercopy.writeUserValue(posix.RtcTime, proc.image.space, arg, &record) catch |e| return mapError(e);
        return 0;
    }
    const handle = devfs.terminalHandle(file.vnode) orelse return negErrno(.ENOTTY);
    return @import("terminal.zig").ioctl(proc, handle, request, arg) catch |err| return mapError(err);
}

fn sysFcntl(proc: *Process, raw: u64, cmd: u64, arg: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    if (cmd == posix.F_GETFD or cmd == posix.F_SETFD) {
        const value = proc.fd_table.closeExecFlag(fd, if (cmd == posix.F_SETFD) arg & posix.FD_CLOEXEC != 0 else null) catch |err| return mapError(err);
        return if (cmd == posix.F_GETFD and value) posix.FD_CLOEXEC else 0;
    }
    if (cmd == posix.F_DUPFD or cmd == posix.F_DUPFD_CLOEXEC) {
        if (arg >= proc.fd_table.limit.current()) return negErrno(.EINVAL);
        return proc.fd_table.dup(fd, @intCast(arg), cmd == posix.F_DUPFD_CLOEXEC) catch |err| return mapError(err);
    }
    const file = proc.fd_table.getRetained(fd) catch |err| return mapError(err);
    defer file.release();
    if (cmd == posix.F_GETFL) return file.statusFlags();
    switch (cmd) {
        posix.F_GETLK, posix.F_SETLK, posix.F_SETLKW, posix.F_OFD_GETLK, posix.F_OFD_SETLK, posix.F_OFD_SETLKW => return @import("file_locks.zig").record(proc, fd, file, cmd, arg) catch |err| return mapError(err),
        else => {},
    }
    if (cmd == posix.F_GETPIPE_SZ or cmd == posix.F_SETPIPE_SZ) {
        const request: ?u64 = if (cmd == posix.F_SETPIPE_SZ) @as(u32, @truncate(arg)) else null;
        const size = vfs.pipe.capacity(file.vnode, request) catch |err| return switch (err) {
            error.NotPipe => negErrno(.EBADF),
            error.CapacityLimit => negErrno(.EPERM),
            else => mapError(err),
        };
        return @intCast(size);
    }
    const mode = file.nonblockingFlag();
    if (cmd != posix.F_SETFL) return negErrno(.EINVAL);
    // musl adds O_LARGEFILE even when only changing O_NONBLOCK on a socket.
    if (arg & ~@as(u64, posix.O_ACCMODE | posix.O_NONBLOCK | posix.O_LARGEFILE) != 0) return negErrno(.EINVAL);
    const bit = mode orelse return negErrno(.EOPNOTSUPP);
    bit.store(arg & posix.O_NONBLOCK != 0, .monotonic);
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
    mm_usercopy.copyToUser(proc.image.space, buf_va, buf[buf.len - need ..]) catch |e| return mapError(e);
    return @intCast(need);
}

// Leave the final link unresolved, including for relative directory walks.
// Filesystem callbacks retain their target across close and descriptor reuse.
noinline fn sysReadlinkat(proc: *Process, dirfd_raw: u64, path_va: u64, dst: u64, size: u64) i64 {
    const capacity: i32 = @bitCast(@as(u32, @truncate(size)));
    if (capacity <= 0) return negErrno(.EINVAL);
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);
    const base = common.pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (base) |dir| dir.release();
    const link = vfs.mount_mod.resolveFinal(base, path, false) catch |e| return mapError(e);
    defer link.release();
    if (link.kind != .symlink) return negErrno(.EINVAL);
    const get = link.ops.readlink orelse return negErrno(.EINVAL);
    const buf = proc.ioBuffer() catch return negErrno(.ENOMEM);
    const target = get(link, buf) catch |e| return mapError(e);
    const length = @min(@as(usize, @intCast(capacity)), target.len);
    mm_usercopy.copyToUser(proc.image.space, dst, target[0..length]) catch |e| return mapError(e);
    return @intCast(length);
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
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = common.pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    vfs.mkdir(cwd, path, @as(u32, @truncate(mode)) & 0o7777 & ~proc.creation_mask.load(.monotonic)) catch |e| return mapError(e);
    return 0;
}

noinline fn sysRenameat2(proc: *Process, args: [6]u64) i64 {
    if (args[4] & ~@as(u64, posix.RENAME_NOREPLACE) != 0) return negErrno(.EINVAL);
    var src: [256]u8 = undefined;
    var dst: [256]u8 = undefined;
    const old = mm_usercopy.copyStringFromUser(proc.image.space, args[1], &src) catch |e| return mapError(e);
    const new = mm_usercopy.copyStringFromUser(proc.image.space, args[3], &dst) catch |e| return mapError(e);
    const from = common.pathBase(proc, args[0], old) catch |e| return mapError(e);
    defer if (from) |node| node.release();
    const to = common.pathBase(proc, args[2], new) catch |e| return mapError(e);
    defer if (to) |node| node.release();
    vfs.rename(from, old, to, new, args[4] != 0) catch |e| return if (e == error.NotSupported) negErrno(.EOPNOTSUPP) else mapError(e);
    return 0;
}

fn resizeFile(proc: *Process, node: *vfs.Vnode, size: u64) i64 {
    if (node.kind == .directory) return negErrno(.EISDIR);
    if (node.kind != .file) return negErrno(.EINVAL);
    if (@as(i64, @bitCast(size)) < 0) return negErrno(.EINVAL);
    if (size > std.math.maxInt(u32)) return negErrno(.EFBIG);
    const resize = node.ops.truncate orelse return negErrno(.EROFS);
    resize(node, size, proc.limits.fsize.current()) catch |e| return common.writeError(proc, e);
    return 0;
}

fn sysResize(proc: *Process, nr: u64, target: u64, size: u64) i64 {
    if (nr == posix.Sys.ftruncate) {
        const fd = castFd(target) orelse return negErrno(.EBADF);
        const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
        defer file.release();
        if (file.flags & posix.O_ACCMODE == posix.O_RDONLY) return negErrno(.EINVAL);
        return resizeFile(proc, file.vnode, size);
    }
    var buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, target, &buf) catch |e| return mapError(e);
    const cwd = proc.retainCwd();
    defer if (cwd) |dir| dir.release();
    const node = vfs.mount_mod.resolve(cwd, path) catch |e| return mapError(e);
    defer node.release();
    node.require(2) catch |e| return mapError(e);
    return resizeFile(proc, node, size);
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
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = common.pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
    defer if (cwd) |dir| dir.release();
    if (flags & ~@as(u64, posix.AT_REMOVEDIR) != 0) return negErrno(.EINVAL);
    const is_dir = (flags & posix.AT_REMOVEDIR) != 0;
    vfs.unlink(cwd, path, is_dir) catch |e| return mapError(e);
    return 0;
}

fn sysChdir(proc: *Process, path_va: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);
    const base = proc.retainCwd();
    defer if (base) |dir| dir.release();
    const dir = vfs.mount_mod.resolve(base, path) catch |e| return mapError(e);
    defer dir.release();
    if (dir.kind != .directory) return negErrno(.ENOTDIR);
    dir.require(1) catch |e| return mapError(e);
    proc.setCwd(dir);
    return 0;
}

fn sysFchdir(proc: *Process, raw: u64) i64 {
    const fd = castFd(raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (file.vnode.kind != .directory) return negErrno(.ENOTDIR);
    file.vnode.require(1) catch |e| return mapError(e);
    proc.setCwd(file.vnode);
    return 0;
}

fn sysOpenat(proc: *Process, dirfd_raw: u64, path_va: u64, flags_raw: u64, mode_raw: u64) i64 {
    var path_buf: [256]u8 = undefined;
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);
    const cwd = common.pathBase(proc, dirfd_raw, path) catch |e| return mapError(e);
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

    return common.publishPair(proc, pipefd_va, .{ pair.read_file, pair.write_file }, cloexec) catch |err| mapError(err);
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
        var ent = maybe_ent orelse break;
        vfs.mount_mod.visibleEntry(file.vnode, &ent);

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
                .symlink => posix.DT_LNK,
                .anonymous => unreachable,
            },
        };
        @memset(kbuf[pos .. pos + rec_len], 0);
        @memcpy(kbuf[pos .. pos + @sizeOf(posix.Dirent64Header)], mem.asBytes(&hdr));
        @memcpy(kbuf[pos + @sizeOf(posix.Dirent64Header) ..][0..name_slice.len], name_slice);
        pos += rec_len;
        cursor += 1;
    }

    if (pos > 0) {
        mm_usercopy.copyToUser(proc.image.space, dirp_va, kbuf[0..pos]) catch |e| return mapError(e);
        // Publish only records successfully delivered to the caller.
        file.dir_cursor = cursor;
        @import("../../fs/events/notify.zig").activity(file.vnode, @import("cater_abi").inotify.IN_ACCESS);
    }
    return @intCast(pos);
}

fn sysLseek(proc: *Process, fd_raw: u64, offset_raw: u64, whence_raw: u64) i64 {
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();

    if (@import("../../fs/vfs/log_stream.zig").Stream.from(file.vnode)) |stream| {
        const target = stream.seek(@bitCast(offset_raw), @truncate(whence_raw)) catch |err| return mapError(err);
        return @intCast(target);
    }
    const new_off = file.seek(@bitCast(offset_raw), @truncate(whence_raw)) catch |e| return mapError(e);
    return @intCast(new_off);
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
    const first_pa = proc.image.space.pinUserPageForCopy(buf_va, true) orelse return negErrno(.EFAULT);
    _ = mm_frame.decRef(first_pa);
    if (buf_va / mm_as.page_size != last / mm_as.page_size) {
        const last_pa = proc.image.space.pinUserPageForCopy(last, true) orelse return negErrno(.EFAULT);
        _ = mm_frame.decRef(last_pa);
    }
    const bounce = proc.ioBuffer() catch return negErrno(.ENOMEM);
    defer std.crypto.secureZero(u8, bounce[0..len]);
    const mode: entropy.Mode = if (flags & posix.GRND_NONBLOCK != 0) .nonblocking else if (len <= 256 and !random) .exact else .stream;
    const n = entropy.read(bounce[0..len], mode) catch |err| return mapError(err);
    mm_usercopy.copyToUser(proc.image.space, buf_va, bounce[0..n]) catch |err| return mapError(err);
    return @intCast(n);
}

fn sysInfo(proc: *Process, addr: u64) i64 {
    const info = @import("../../process/monitor.zig").linuxInfo();
    mm_usercopy.writeUserValue(posix.SysInfo, proc.image.space, addr, &info) catch |e| return mapError(e);
    return 0;
}

fn sysUname(proc: *Process, uts_va: u64) i64 {
    var uts: posix.UtsName = .{};
    const identity = @import("../../core/identity.zig");
    copyZ(&uts.sysname, identity.name);
    copyZ(&uts.nodename, "cater-qemu");
    copyZ(&uts.release, identity.release);
    copyZ(&uts.version, identity.description);
    copyZ(&uts.machine, @import("../../hal/hal.zig").machine_name);
    copyZ(&uts.domainname, "(none)");
    mm_usercopy.writeUserValue(posix.UtsName, proc.image.space, uts_va, &uts) catch |e| return mapError(e);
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
        proc.image.space.residency(address + done * mm_as.page_size, chunk) catch return negErrno(.ENOMEM);
        mm_usercopy.copyToUser(proc.image.space, out + done, chunk) catch |e| return mapError(e);
        done += chunk.len;
    }
    return 0;
}

fn sysMsync(proc: *Process, address: u64, length: u64, flags: u64) i64 {
    proc.image.space.mapping_mutex.lock();
    defer proc.image.space.mapping_mutex.unlock();
    if (flags != posix.MS_SYNC) return negErrno(.EINVAL);
    const end = mappings.endOf(address, length) catch |err| return mapError(err);
    if (!proc.image.space.covers(address, end)) return negErrno(.ENOMEM);
    proc.image.files.sync(address, end) catch |e| return mapError(e);
    return 0;
}

fn sysMunmap(proc: *Process, addr_va: u64, length: u64) i64 {
    proc.image.space.mapping_mutex.lock();
    defer proc.image.space.mapping_mutex.unlock();
    if (length == 0) return negErrno(.EINVAL);
    proc.image.files.unmap(proc.image.space, addr_va, length) catch |e| return mapError(e);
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
    proc.image.space.protect(address, end, access, proc.limits.memory()) catch |err| switch (err) {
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
    proc.image.space.mapping_mutex.lock();
    defer proc.image.space.mapping_mutex.unlock();
    const access = pageAccess(prot) catch |err| return mapError(err);
    const sharing = flags & (posix.MAP_SHARED | posix.MAP_PRIVATE);
    if (sharing != posix.MAP_SHARED and sharing != posix.MAP_PRIVATE) return negErrno(.EINVAL);
    const shared = sharing == posix.MAP_SHARED;
    const hints = posix.MAP_DENYWRITE | posix.MAP_EXECUTABLE | posix.MAP_STACK;
    if (flags & ~@as(u64, posix.MAP_SHARED | posix.MAP_PRIVATE | posix.MAP_FIXED | posix.MAP_ANONYMOUS | hints) != 0)
        return negErrno(.EINVAL);
    const fixed: ?u64 = if (flags & posix.MAP_FIXED != 0) addr_hint else null;
    if (fixed) |base| {
        const end = mappings.endOf(base, length) catch |e| return mapError(e);
        if (proc.image.files.overlaps(base, end)) return negErrno(.EBUSY);
    }
    const request = mm_as.Mapping{
        .access = access,
        .shared = shared,
        .budget = proc.limits.memory(),
        .placement = if (fixed) |base| .{ .replace = base } else .automatic,
    };
    if (flags & posix.MAP_ANONYMOUS != 0) {
        const va = proc.image.space.mapAnonymous(length, request) catch |e| return mapError(e);
        return @intCast(va);
    }

    if (offset % mm_as.page_size != 0 or offset > std.math.maxInt(i64)) return negErrno(.EINVAL);
    const fd = castFd(fd_raw) orelse return negErrno(.EBADF);
    const file = proc.fd_table.getRetained(fd) catch |e| return mapError(e);
    defer file.release();
    if (!file.vnode.hasByteOffsets()) return negErrno(.ENODEV);
    const mode = file.flags & posix.O_ACCMODE;
    if (mode != posix.O_RDONLY and mode != posix.O_RDWR) return negErrno(.EACCES);
    if (shared) {
        if (fixed != null or prot == posix.PROT_NONE) return negErrno(.EINVAL);
        if (access.execute or (access.write and mode != posix.O_RDWR)) return negErrno(.EACCES);
        const va = proc.image.files.map(proc.image.space, file.vnode, offset, length, access.write, request.budget) catch |e| return mapError(e);
        return @intCast(va);
    }
    proc.image.space.checkSnapshot(length, request) catch |e| return mapError(e);
    const vmo = file.snapshot(offset, mem.alignForward(u64, length, mm_as.page_size)) catch |e| return mapError(e);
    defer if (vmo) |object| object.release();
    const va = proc.image.space.mapSnapshot(vmo, length, request) catch |e| return mapError(e);
    return @intCast(va);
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
    const path = mm_usercopy.copyStringFromUser(proc.image.space, path_va, &path_buf) catch |e| return mapError(e);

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

    copyUserStringArray(gpa, proc.image.space, argv_va, &argv_list) catch |e| return mapError(e);
    copyUserStringArray(gpa, proc.image.space, envp_va, &envp_list) catch |e| return mapError(e);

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

fn copyZ(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}
