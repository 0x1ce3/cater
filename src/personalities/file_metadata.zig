//! Layer 4 Linux metadata queries and timestamp updates. Resolve a retained
//! target once. All copyin precedes mutation, and copyout occurs after the
//! filesystem has released its locks.

const p = @import("../abi/posix.zig");
const copy = @import("../mm/usercopy.zig");
const vfs = @import("../subsystems/vfs/mod.zig");
const fields = @import("../subsystems/vfs/timestamps.zig");
const Process = @import("../subsystems/proc/process.zig").Process;
const common = @import("posix_common.zig");

fn fileNode(proc: *Process, raw: u64) !*vfs.Vnode {
    const fd = common.castFd(raw) orelse return error.BadFd;
    const file = try proc.fd_table.getRetained(fd);
    defer file.release();
    file.vnode.retain();
    return file.vnode;
}

fn resolve(proc: *Process, dir: u64, address: u64, flags: u32) !*vfs.Vnode {
    var storage: [256]u8 = undefined;
    const empty = flags & p.AT_EMPTY_PATH != 0;
    const path: []const u8 = if (empty and address == 0) "" else try copy.copyStringFromUser(proc.image.space, address, &storage);
    if (path.len == 0 and !empty) return error.NotFound;
    const base = try common.pathBase(proc, dir, path);
    if (path.len == 0) return base orelse try vfs.mount_mod.resolve(null, "/");
    defer if (base) |node| node.release();
    return vfs.mount_mod.resolveFinal(base, path, flags & p.AT_SYMLINK_NOFOLLOW == 0);
}

/// Check a legacy pathname as Cater's single root identity. Executing a
/// regular file still requires at least one execute bit.
pub fn access(proc: *Process, path: u64, mode: u64) !i64 {
    if (mode > 7) return error.InvalidArgument;
    const node = try resolve(proc, @bitCast(@as(i64, p.AT_FDCWD)), path, 0);
    defer node.release();
    return checkAccess(node, mode);
}

fn checkAccess(node: *vfs.Vnode, mode: u64) !i64 {
    if (mode > 7) return error.InvalidArgument;
    try node.require(@intCast(mode));
    const metadata = node.ops.stat(node);
    if (mode & 1 != 0 and metadata.kind == .file and metadata.mode & 0o111 == 0) return p.negErrno(.EACCES);
    return 0;
}

/// Decode flag-bearing calls separately from their older Linux variants.
/// Copy the complete symbolic target before resolving the destination.
pub noinline fn operations(proc: *Process, nr: u64, a: [6]u64) !i64 {
    if (nr == p.Sys.linkat or nr == p.Sys.symlinkat) {
        const symbolic = nr == p.Sys.symlinkat;
        var buf: [256]u8 = undefined;
        const path = try copy.copyStringFromUser(proc.image.space, if (symbolic) a[2] else a[3], &buf);
        if (path.len == 0) return error.NotFound;
        const base = try common.pathBase(proc, if (symbolic) a[1] else a[2], path);
        defer if (base) |dir| dir.release();
        if (symbolic) {
            const text = try proc.ioBuffer();
            const target = try copy.copyStringFromUser(proc.image.space, a[0], text[0..4096]);
            try vfs.symlink(base, path, target);
        } else {
            const flags: u32 = @truncate(a[4]);
            if (flags & ~(p.AT_SYMLINK_FOLLOW | p.AT_EMPTY_PATH) != 0) return error.InvalidArgument;
            var opts = flags & p.AT_EMPTY_PATH;
            if (flags & p.AT_SYMLINK_FOLLOW == 0) opts |= p.AT_SYMLINK_NOFOLLOW;
            const source = try resolve(proc, a[0], a[1], opts);
            defer source.release();
            if (source.kind == .directory) return p.negErrno(.EPERM);
            try vfs.link(source, base, path);
        }
        return 0;
    }
    const checking = nr == p.Sys.faccessat or nr == p.Sys.faccessat2;
    const flags: u32 = if (nr == p.Sys.faccessat2 or nr == p.Sys.fchmodat2) @truncate(a[3]) else 0;
    const supported = p.AT_EMPTY_PATH | p.AT_SYMLINK_NOFOLLOW | @as(u32, if (checking) p.AT_EACCESS else 0);
    if (flags & ~supported != 0) return error.InvalidArgument;
    const node = if (nr == p.Sys.fchmod) try fileNode(proc, a[0]) else try resolve(proc, a[0], a[1], flags);
    defer node.release();
    if (checking) return checkAccess(node, a[2]);
    if (node.kind == .symlink) return error.NotSupported;
    const change = node.ops.chmod orelse return if (node.ops.write == null) error.ReadOnlyFs else error.NotSupported;
    try change(node, @as(u32, @truncate(if (nr == p.Sys.fchmod) a[1] else a[2])) & 0o7777);
    return 0;
}

fn value(ts: p.Timespec) !fields.Value {
    return switch (ts.tv_nsec) {
        p.UTIME_NOW => .now,
        p.UTIME_OMIT => .keep,
        0...999_999_999 => .{ .exact = .{ .sec = ts.tv_sec, .nsec = @intCast(ts.tv_nsec) } },
        else => error.InvalidArgument,
    };
}

fn update(proc: *Process, args: [6]u64) !i64 {
    const change = if (args[2] == 0) fields.Update{} else blk: {
        const times = try copy.readUserValue([2]p.Timespec, proc.image.space, args[2]);
        break :blk fields.Update{ .access = try value(times[0]), .modify = try value(times[1]) };
    };
    if (change.omitted()) return 0;
    const flags: u32 = @truncate(args[3]);
    if (flags & ~(p.AT_EMPTY_PATH | p.AT_SYMLINK_NOFOLLOW) != 0) return error.InvalidArgument;
    // futimens uses a null path with no flags and an actual file descriptor.
    const node = if (args[1] == 0) blk: {
        if (@as(i32, @truncate(@as(i64, @bitCast(args[0])))) == p.AT_FDCWD) return error.BadUserPointer;
        if (flags != 0) return error.InvalidArgument;
        break :blk try fileNode(proc, args[0]);
    } else try resolve(proc, args[0], args[1], flags);
    defer node.release();
    const apply = node.ops.set_times orelse return error.ReadOnlyFs;
    try apply(node, change);
    return 0;
}

fn stamp(v: fields.Stamp) p.StatxTimestamp {
    return .{ .tv_sec = v.sec, .tv_nsec = v.nsec };
}

fn extended(st: vfs.NodeStat, basic: p.Stat) p.Statx {
    const birth = st.times.birth;
    return .{
        .stx_mask = p.STATX_BASIC_STATS | (if (birth != null) p.STATX_BTIME else 0),
        .stx_blksize = @intCast(basic.st_blksize),
        .stx_nlink = @intCast(basic.st_nlink),
        .stx_uid = basic.st_uid,
        .stx_gid = basic.st_gid,
        .stx_mode = @intCast(basic.st_mode),
        .stx_ino = st.ino,
        .stx_size = st.size,
        .stx_blocks = @intCast(basic.st_blocks),
        .stx_atime = stamp(st.times.access),
        .stx_mtime = stamp(st.times.modify),
        .stx_ctime = stamp(st.times.change),
        .stx_btime = if (birth) |b| stamp(b) else .{},
    };
}

/// Handle legacy stat, extended stat and explicit times through the same path.
pub fn dispatch(proc: *Process, nr: u64, args: [6]u64) !i64 {
    if (nr == p.Sys.utimensat) return update(proc, args);
    const statx = nr == p.Sys.statx;
    const node = if (nr == p.Sys.fstat) try fileNode(proc, args[0]) else blk: {
        const flags: u32 = @truncate(if (statx) args[2] else args[3]);
        const sync = p.AT_STATX_FORCE_SYNC | p.AT_STATX_DONT_SYNC;
        const valid = p.AT_EMPTY_PATH | p.AT_SYMLINK_NOFOLLOW | p.AT_NO_AUTOMOUNT;
        if (flags & ~(valid | (if (statx) sync else 0)) != 0) return error.InvalidArgument;
        if (statx and (flags & sync == sync or args[3] & p.STATX_RESERVED != 0)) return error.InvalidArgument;
        break :blk try resolve(proc, args[0], args[1], flags);
    };
    defer node.release();
    const st = node.ops.stat(node);
    const basic = buildPosixStat(st);
    if (statx) {
        try copy.writeUserValue(p.Statx, proc.image.space, args[4], &extended(st, basic));
    } else {
        const out = if (nr == p.Sys.fstat) args[1] else args[2];
        try copy.writeUserValue(p.Stat, proc.image.space, out, &basic);
    }
    return 0;
}

fn buildPosixStat(st: vfs.NodeStat) p.Stat {
    const type_bits: u32 = switch (st.kind) {
        .file => p.S_IFREG,
        .directory => p.S_IFDIR,
        .char_dev => p.S_IFCHR,
        .fifo => p.S_IFIFO,
        .socket => p.S_IFSOCK,
        .symlink => p.S_IFLNK,
        .anonymous => 0,
    };
    return .{
        .st_ino = st.ino,
        .st_nlink = st.links,
        .st_atime = st.times.access.sec,
        .st_atime_nsec = st.times.access.nsec,
        .st_mtime = st.times.modify.sec,
        .st_mtime_nsec = st.times.modify.nsec,
        .st_ctime = st.times.change.sec,
        .st_ctime_nsec = st.times.change.nsec,
        .st_mode = type_bits | (st.mode & 0o7777),
        .st_size = @intCast(st.size),
        .st_blocks = @intCast(st.sectors_used orelse (st.size + 511) / 512),
    };
}
