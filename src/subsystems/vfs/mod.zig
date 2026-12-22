//! Layer 3 Virtual Filesystem (VFS) Executive facade.
//!
//! Coordinates mounting of the Limine USTAR Initrd (`tarfs` at `/`), writable
//! heap filesystem (`ramfs` at `/tmp`), persistent FAT32 data at `/data`, and device tree
//! (`devfs` at `/dev`) and process inspection at `/proc`, exposing unified `FileObject` open/stat/mkdir/unlink
//! and anonymous `pipe` creation to `subsystems/proc` and `personalities/`.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const fatfs = @import("fatfs.zig");
const boot_info = @import("../../boot/boot_info.zig");
const mm_slab = @import("../../mm/slab.zig");
const log = @import("../../ke/log.zig");
const posix_abi = @import("../../abi/posix.zig");

pub const vnode = @import("vnode.zig");
pub const file_object = @import("file_object.zig");
pub const mount_mod = @import("mount.zig");
pub const tarfs = @import("tarfs.zig");
pub const ramfs = @import("ramfs.zig");
pub const devfs = @import("devfs.zig");
pub const pipe = @import("pipe.zig");

pub const Vnode = vnode.Vnode;
pub const VfsError = vnode.VfsError;
pub const NodeKind = vnode.NodeKind;
pub const NodeStat = vnode.NodeStat;
pub const DirEntry = vnode.DirEntry;
pub const FileObject = file_object.FileObject;

var vfs_ready: bool = false;

/// Mounts `/`, `/tmp`, `/dev` and `/proc` from `BootInfo.modules`.
pub fn initFromBootInfo(info: *const boot_info.BootInfo) VfsError!void {
    const gpa = mm_slab.allocator();

    // Locate the USTAR Initrd boot module, if provided by Limine.
    var initrd_bytes: []const u8 = &.{};
    var initrd_path: []const u8 = "(none)";
    if (info.modules.len > 0) {
        initrd_bytes = info.modules[0].bytes();
        initrd_path = info.modules[0].path;
    }

    const root_node = if (initrd_bytes.len > 0)
        try tarfs.mountFromBytes(gpa, initrd_bytes)
    else
        try ramfs.createRoot(gpa);
    defer root_node.release();
    try mount_mod.mount("/", root_node);

    const tmp_root = try ramfs.createRoot(gpa);
    defer tmp_root.release();
    try mount_mod.mount("/tmp", tmp_root);

    const dev_root = devfs.rootVnode();
    defer dev_root.release();
    try mount_mod.mount("/dev", dev_root);

    const proc_root = try @import("../procfs/mod.zig").root();
    defer proc_root.release();
    try mount_mod.mount("/proc", proc_root);

    vfs_ready = true;
    log.info(.vfs, "Mounted VFS: / (tarfs {s}, {d} bytes), /tmp (ramfs), /dev (devfs), /proc (procfs)", .{
        initrd_path,
        initrd_bytes.len,
    });
}

/// Mounts the optional writable disk before any application starts.
pub fn mountData(disk: block.Device) VfsError!void {
    const root = try fatfs.mount(mm_slab.allocator(), disk);
    defer root.release();
    try mount_mod.mount("/data", root);
    log.info(.vfs, "Mounted /data (FAT32)", .{});
}

/// Returns true once the VFS root and core mounts are online.
pub fn isReady() bool {
    return vfs_ready;
}

/// Open relative to an optional directory. A null base selects the root.
pub fn open(base: ?*Vnode, raw_path: []const u8, flags: u32, mode: u32) VfsError!*FileObject {
    const create = flags & posix_abi.O_CREAT != 0;
    const exclusive = create and flags & posix_abi.O_EXCL != 0;
    if (flags & posix_abi.O_ACCMODE == posix_abi.O_ACCMODE or
        (create and flags & posix_abi.O_DIRECTORY != 0)) return error.InvalidPath;
    var open_flags = flags;
    const follow = !exclusive and flags & posix_abi.O_NOFOLLOW == 0;
    const target = if (mount_mod.resolveFinal(base, raw_path, follow)) |existing| blk: {
        if (exclusive) {
            existing.release();
            return error.AlreadyExists;
        }
        break :blk existing;
    } else |err| blk: {
        if (err != error.NotFound or !create or raw_path.len == 0 or raw_path[raw_path.len - 1] == '/') return err;
        const info = try mount_mod.mutationParent(base, raw_path);
        defer info.parent.release();
        const create_fn = info.parent.ops.create orelse return error.ReadOnlyFs;
        const created = create_fn(info.parent, info.leaf_name, mode) catch |e| {
            if (e != error.AlreadyExists or exclusive) return e;
            break :blk try mount_mod.child(info.parent, info.leaf_name);
        };
        // A fresh inode is already empty. Truncating it after publication
        // could discard a concurrent writer's data and emit a false change.
        open_flags &= ~posix_abi.O_TRUNC;
        break :blk created;
    };
    defer target.release();
    return openNode(target, open_flags);
}

/// Apply ordinary open checks to a retained path or a device peer. The
/// caller pins the original node until this function returns.
pub fn openNode(target: *Vnode, flags: u32) VfsError!*FileObject {
    if ((flags & posix_abi.O_DIRECTORY) != 0 and target.kind != .directory) {
        return error.NotADirectory;
    }
    if (target.kind == .symlink) return error.LinkLoop;
    // Anonymous streams have per-description state. A path lookup may
    // inspect them but must never synthesize an opposite pipe endpoint.
    if (target.kind == .socket or target.kind == .fifo or target.kind == .anonymous) return error.SocketPath;
    const acc = flags & posix_abi.O_ACCMODE;
    if (target.kind == .char_dev and acc != posix_abi.O_RDONLY and target.ops.write == null and target.ops.write_stream == null and target.ops.open_instance == null)
        return error.PermissionDenied;
    if (target.kind == .directory and acc != posix_abi.O_RDONLY) {
        return error.IsADirectory;
    }
    if ((flags & posix_abi.O_TRUNC) != 0 and acc != posix_abi.O_RDONLY and target.kind == .file) {
        const trunc_fn = target.ops.truncate orelse return error.ReadOnlyFs;
        try trunc_fn(target, 0, 0);
    }

    const file = try FileObject.create(mm_slab.allocator(), target, flags);
    errdefer file.release();
    if (target.ops.open_instance) |open_instance| {
        const instance = try open_instance(target, flags);
        file.vnode.release();
        file.vnode = instance;
    }
    return file;
}

/// Return metadata for the object reached from the selected directory.
pub fn statPath(base: ?*Vnode, raw_path: []const u8) VfsError!NodeStat {
    const node = try mount_mod.resolve(base, raw_path);
    defer node.release();
    return node.ops.stat(node);
}

/// Create a socket directory entry and return its stable inode identity.
/// Unlinking the entry never closes or changes an open transport.
pub fn createSocket(base: ?*Vnode, path: []const u8, mode: u32) VfsError!u64 {
    const info = try mount_mod.mutationParent(base, path);
    defer info.parent.release();
    const create = info.parent.ops.create_socket orelse
        return if (info.parent.ops.create == null) error.ReadOnlyFs else error.NotSupported;
    const node = try create(info.parent, info.leaf_name, mode);
    defer node.release();
    return node.ino;
}

/// Create the final directory without creating missing parents.
pub fn mkdir(base: ?*Vnode, raw_path: []const u8, mode: u32) VfsError!void {
    const info = try mount_mod.mutationParent(base, raw_path);
    defer info.parent.release();
    const mkdir_fn = info.parent.ops.mkdir orelse return error.ReadOnlyFs;
    const created = try mkdir_fn(info.parent, info.leaf_name, mode);
    created.release();
}

/// Remove only the specified socket inode at a bound pathname.
pub fn unlinkSocket(base: ?*Vnode, path: []const u8, inode: u64) VfsError!void {
    const info = try mount_mod.mutationParent(base, path);
    defer info.parent.release();
    const remove = info.parent.ops.unlink_socket orelse return error.NotFound;
    try remove(info.parent, info.leaf_name, inode);
}

/// Remove a file or an empty directory relative to a retained base.
pub fn unlink(base: ?*Vnode, raw_path: []const u8, is_dir: bool) VfsError!void {
    const info = try mount_mod.mutationParent(base, raw_path);
    defer info.parent.release();
    if (!is_dir and raw_path[raw_path.len - 1] == '/') return error.NotADirectory;
    const unlink_fn = info.parent.ops.unlink orelse return error.ReadOnlyFs;
    try unlink_fn(info.parent, info.leaf_name, is_dir);
}

fn moveParent(base: ?*Vnode, path: []const u8) VfsError!mount_mod.ParentLookup {
    const info = try mount_mod.mutationParent(base, path);
    errdefer info.parent.release();
    if (path[path.len - 1] == '/') {
        const node = try mount_mod.child(info.parent, info.leaf_name);
        defer node.release();
        if (node.kind != .directory) return error.NotADirectory;
    }
    return info;
}

/// Resolve both parents independently and publish a single filesystem move.
pub fn rename(old_base: ?*Vnode, old: []const u8, new_base: ?*Vnode, new: []const u8, exclusive: bool) VfsError!void {
    const from = try moveParent(old_base, old);
    defer from.parent.release();
    const to = try moveParent(new_base, new);
    defer to.parent.release();
    if (from.parent.ops != to.parent.ops) return error.CrossDevice;
    const move = from.parent.ops.rename orelse return error.ReadOnlyFs;
    try move(from.parent, from.leaf_name, to.parent, to.leaf_name, exclusive);
}

/// Returns true if `path` exists in the VFS.
pub fn exists(path: []const u8) bool {
    _ = statPath(null, path) catch return false;
    return true;
}

/// Reads an entire regular file at `raw_path` into a newly allocated buffer owned by `allocator`.
pub fn readFileAlloc(allocator: mem.Allocator, base: ?*Vnode, raw_path: []const u8) VfsError![]u8 {
    const file = try open(base, raw_path, posix_abi.O_RDONLY, 0);
    defer file.release();
    return readContentsAlloc(allocator, file);
}

/// Read a freshly opened file from its initial cursor. The caller retains
/// the description so an executable and its bytes have identical identity.
pub fn readContentsAlloc(allocator: mem.Allocator, file: *FileObject) VfsError![]u8 {
    const st = file.stat();
    if (st.kind != .file) return error.IsADirectory;
    const size: usize = @intCast(st.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);

    var total: usize = 0;
    while (total < size) {
        const n = try file.read(buf[total..]);
        // An image truncated after stat is incomplete. Free the original
        // allocation with its full length and keep the current process live.
        if (n == 0) return error.IoError;
        total += n;
    }
    return buf;
}

/// Creates a connected POSIX anonymous pipe pair.
pub fn createPipe(extra_flags: u32) error{OutOfMemory}!pipe.PipePair {
    return pipe.createPair(mm_slab.allocator(), extra_flags);
}
