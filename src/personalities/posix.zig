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
const messages = @import("messages.zig");
const sockets = @import("sockets.zig");
const common = @import("posix_common.zig");
const mapError = common.mapError;
const castFd = common.castFd;
const mappings = @import("../subsystems/proc/file_mappings.zig");
const proc_mod = @import("../subsystems/proc/process.zig");
const fd_table_mod = @import("../subsystems/proc/fd_table.zig");
const posix = @import("../abi/posix.zig");
const signals = @import("signals.zig");
const threads = @import("threads.zig");

const Process = proc_mod.Process;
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
        posix.Sys.eventfd2, posix.Sys.timerfd_create, posix.Sys.timerfd_settime, posix.Sys.timerfd_gettime => @import("events.zig").dispatch(proc, nr, args),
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
        posix.Sys.pread64 => sysPread(proc, args[0], args[1], args[2], args[3]),
        posix.Sys.getrandom => sysGetrandom(proc, args[0], args[1], args[2]),
        posix.Sys.read,
        posix.Sys.write,
        posix.Sys.readv,
        posix.Sys.writev,
        posix.Sys.sendto,
        posix.Sys.recvfrom,
        posix.Sys.sendmsg,
        posix.Sys.recvmsg,
        posix.Sys.sendmmsg,
        posix.Sys.recvmmsg,
        => messages.dispatch(proc, nr, args),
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
    // musl adds O_LARGEFILE even when only changing O_NONBLOCK on a socket.
    if (arg & ~@as(u64, posix.O_ACCMODE | posix.O_NONBLOCK | posix.O_LARGEFILE) != 0) return negErrno(.EINVAL);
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
    if (src.vnode.kind != .file or dst.vnode.kind == .anonymous or src.vnode == dst.vnode or dst.flags & posix.O_APPEND != 0)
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
    if (clk_id != posix.CLOCK_REALTIME and clk_id != posix.CLOCK_MONOTONIC and clk_id != posix.CLOCK_BOOTTIME) return negErrno(.EINVAL);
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
        .anonymous => 0,
    };
    return .{
        .st_ino = st.ino,
        .st_mode = type_bits | (st.mode & 0o7777),
        .st_size = @intCast(st.size),
        .st_blocks = @intCast((st.size + 511) / 512),
    };
}

fn copyZ(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}
