//! Layer 3 Virtual Filesystem (VFS) Executive facade.
//!
//! Coordinates mounting of the Limine USTAR Initrd (`tarfs` at `/`), writable
//! volatile ext2 (`/tmp`), persistent data at `/data`, read-only media at `/media`, device tree
//! (`devfs` at `/dev`) and process inspection at `/proc`, exposing unified `FileObject` open/stat/mkdir/unlink
//! and anonymous `pipe` creation to `subsystems/proc` and `personalities/`.

const std = @import("std");
const mem = std.mem;
const block = @import("../../drivers/block/device.zig");
const fatfs = @import("../fat/vfs.zig");
const extfs = @import("../ext/extfs.zig");
const boot_info = @import("../../boot/boot_info.zig");
const mm_slab = @import("../../memory/slab.zig");
const log = @import("../../core/diagnostics/log.zig");
const posix_abi = @import("cater_abi").posix;

pub const vnode = @import("vnode.zig");
pub const file_object = @import("file_object.zig");
pub const mount_mod = @import("mount.zig");
pub const tarfs = @import("../tarfs.zig");
pub const devfs = @import("../devfs.zig");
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
    var initrd_path: []const u8 = "volatile ext2";
    if (info.modules.len > 0) {
        initrd_bytes = info.modules[0].bytes();
        initrd_path = info.modules[0].path;
    }

    const root_node = if (initrd_bytes.len > 0)
        try tarfs.mountFromBytes(gpa, initrd_bytes)
    else
        try extfs.temporary(gpa);
    defer root_node.release();
    try mount_mod.mount("/", root_node);

    const tmp_root = try extfs.temporary(gpa);
    defer tmp_root.release();
    try mount_mod.mount("/tmp", tmp_root);

    const dev_root = devfs.rootVnode();
    defer dev_root.release();
    try mount_mod.mount("/dev", dev_root);

    const proc_root = try @import("../procfs/mod.zig").root();
    defer proc_root.release();
    try mount_mod.mount("/proc", proc_root);

    vfs_ready = true;
    log.info(.vfs, "Mounted VFS: / ({s}, {d} module bytes), /tmp (volatile ext2), /dev (devfs), /proc (procfs)", .{
        initrd_path,
        initrd_bytes.len,
    });
}

/// Mounts the optional writable disk before any application starts.
pub fn mountData(disk: block.Device) VfsError!void {
    var family: @import("../ext/lwext4.zig").Family = undefined;
    const ext = @import("../ext/lwext4.zig").present(disk) catch return error.IoError;
    var fat_label: []const u8 = undefined;
    const root = if (ext) try extfs.mount(mm_slab.allocator(), disk, &family) else try fatfs.mount(mm_slab.allocator(), disk, &fat_label);
    defer root.release();
    try mount_mod.mount("/data", root);
    log.info(.vfs, "Mounted /data ({s})", .{if (ext) @tagName(family) else fat_label});
}

/// Probe read-only sources before starting PID 1. Skip unrelated boot disks.
pub fn mountMedia(disk: block.Device) VfsError!bool {
    const media = @import("../media/mod.zig");
    const family = try media.detect(disk) orelse return false;
    const root = try media.mount(mm_slab.allocator(), disk, family);
    defer root.release();
    try mount_mod.mount("/media", root);
    log.info(.vfs, "Mounted /media ({s}, read-only)", .{@tagName(family)});
    return true;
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
    const follow = !exclusive and flags & posix_abi.O_NOFOLLOW == 0;
    var creation: mount_mod.Creation = .{ .mode = mode, .exclusive = exclusive };
    const target = try mount_mod.walk(base, raw_path, follow, if (create) &creation else null);
    defer target.release();
    if (exclusive and !creation.created) return error.AlreadyExists;
    // A new inode is already empty. Retrying truncate after publication
    // could erase a concurrent write or deny the creating descriptor.
    return openChecked(target, if (creation.created) flags & ~posix_abi.O_TRUNC else flags, creation.created);
}

/// Pin the executable after checking search and execute rights. The loader
/// owns this description and never exposes its read access to userspace.
pub fn openExecutable(base: ?*Vnode, path: []const u8) VfsError!*FileObject {
    const target = try mount_mod.resolve(base, path);
    defer target.release();
    if (target.kind != .file) return error.PermissionDenied;
    try target.require(1);
    return FileObject.create(mm_slab.allocator(), target, posix_abi.O_RDONLY);
}

/// Apply ordinary open checks to a retained path or a device peer. The
/// caller pins the original node until this function returns.
pub fn openNode(target: *Vnode, flags: u32) VfsError!*FileObject {
    return openChecked(target, flags, false);
}

fn openChecked(target: *Vnode, flags: u32, created: bool) VfsError!*FileObject {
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
    if (!created) try target.require(switch (acc) {
        posix_abi.O_RDONLY => 4,
        posix_abi.O_WRONLY => 2,
        else => 6,
    });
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

/// Store the target literally. Relative names are interpreted at lookup.
pub fn symlink(base: ?*Vnode, path: []const u8, target: []const u8) VfsError!void {
    if (target.len == 0) return error.NotFound;
    const info = try mount_mod.mutationParent(base, path);
    defer info.parent.release();
    if (path[path.len - 1] == '/') return error.NotFound;
    const make = info.parent.ops.symlink orelse return if (info.parent.ops.create == null) error.ReadOnlyFs else error.NotSupported;
    try make(info.parent, info.leaf_name, target);
}

/// Add a directory entry for a retained inode within the same volume.
pub fn link(source: *Vnode, base: ?*Vnode, path: []const u8) VfsError!void {
    const info = try mount_mod.mutationParent(base, path);
    defer info.parent.release();
    if (path[path.len - 1] == '/') return error.NotFound;
    if (source.ops.link != info.parent.ops.link) return error.CrossDevice;
    const make = info.parent.ops.link orelse return if (info.parent.ops.create == null) error.ReadOnlyFs else error.NotSupported;
    try make(info.parent, info.leaf_name, source);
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
