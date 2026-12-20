//! Layer 3 Virtual Filesystem (VFS) Executive facade.
//!
//! Coordinates mounting of the Limine USTAR Initrd (`tarfs` at `/`), writable
//! heap filesystem (`ramfs` at `/tmp`), persistent FAT32 data at `/data`, and device tree
//! (`devfs` at `/dev`), exposing unified `FileObject` open/stat/mkdir/unlink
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

/// Mounts `/`, `/tmp`, and `/dev` from `BootInfo.modules`.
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

    vfs_ready = true;
    log.info(.vfs, "Mounted VFS: / (tarfs {s}, {d} bytes), /tmp (ramfs), /dev (devfs)", .{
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

/// Normalizes `raw_path` relative to `cwd` into `out_buf`.
pub fn normalizePath(cwd: []const u8, raw_path: []const u8, out_buf: []u8) VfsError![]const u8 {
    return mount_mod.normalizePath(cwd, raw_path, out_buf);
}

/// Opens `raw_path` (resolved relative to `cwd`) with POSIX `flags` and optional creation `mode`.
pub fn open(cwd: []const u8, raw_path: []const u8, flags: u32, mode: u32) VfsError!*FileObject {
    var path_buf: [256]u8 = undefined;
    const canon = try mount_mod.normalizePath(cwd, raw_path, &path_buf);

    var target: *Vnode = undefined;
    if (mount_mod.lookupCanonical(canon)) |existing| {
        target = existing;
    } else |err| {
        if (err != error.NotFound or (flags & posix_abi.O_CREAT) == 0) {
            return err;
        }
        const parent_info = try mount_mod.lookupParentCanonical(canon);
        defer parent_info.parent.release();
        const create_fn = parent_info.parent.ops.create orelse return error.ReadOnlyFs;
        target = try create_fn(parent_info.parent, parent_info.leaf_name, mode);
    }
    defer target.release();

    if ((flags & posix_abi.O_DIRECTORY) != 0 and target.kind != .directory) {
        return error.NotADirectory;
    }
    const acc = flags & posix_abi.O_ACCMODE;
    if (target.kind == .directory and acc != posix_abi.O_RDONLY) {
        return error.IsADirectory;
    }
    if ((flags & posix_abi.O_TRUNC) != 0 and acc != posix_abi.O_RDONLY and target.kind == .file) {
        const trunc_fn = target.ops.truncate orelse return error.ReadOnlyFs;
        try trunc_fn(target, 0);
    }

    return FileObject.create(mm_slab.allocator(), target, flags);
}

/// Queries metadata (`NodeStat`) for `raw_path` resolved relative to `cwd`.
pub fn statPath(cwd: []const u8, raw_path: []const u8) VfsError!NodeStat {
    var path_buf: [256]u8 = undefined;
    const canon = try mount_mod.normalizePath(cwd, raw_path, &path_buf);
    const node = try mount_mod.lookupCanonical(canon);
    defer node.release();
    return node.ops.stat(node);
}

/// Creates a new directory at `raw_path` resolved relative to `cwd`.
pub fn mkdir(cwd: []const u8, raw_path: []const u8, mode: u32) VfsError!void {
    var path_buf: [256]u8 = undefined;
    const canon = try mount_mod.normalizePath(cwd, raw_path, &path_buf);
    const parent_info = try mount_mod.lookupParentCanonical(canon);
    defer parent_info.parent.release();
    const mkdir_fn = parent_info.parent.ops.mkdir orelse return error.ReadOnlyFs;
    const created = try mkdir_fn(parent_info.parent, parent_info.leaf_name, mode);
    created.release();
}

/// Removes a file or empty directory at `raw_path` resolved relative to `cwd`.
pub fn unlink(cwd: []const u8, raw_path: []const u8, is_dir: bool) VfsError!void {
    // Preserve the final component until we know it is safe to remove.
    const path = mem.trimEnd(u8, raw_path, "/");
    const leaf = if (mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    if (mem.eql(u8, leaf, ".") or mem.eql(u8, leaf, "..")) return error.InvalidPath;
    if (!is_dir and path.len != raw_path.len) return error.NotADirectory;
    var path_buf: [256]u8 = undefined;
    const canon = try mount_mod.normalizePath(cwd, raw_path, &path_buf);
    const parent_info = try mount_mod.lookupParentCanonical(canon);
    defer parent_info.parent.release();
    const unlink_fn = parent_info.parent.ops.unlink orelse return error.ReadOnlyFs;
    try unlink_fn(parent_info.parent, parent_info.leaf_name, is_dir);
}

fn movePath(cwd: []const u8, raw: []const u8, buf: []u8) VfsError![]const u8 {
    if (raw.len == 0) return error.NotFound;
    const path = mem.trimEnd(u8, raw, "/");
    const leaf = if (mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    if (mem.eql(u8, leaf, ".") or mem.eql(u8, leaf, "..")) return error.InvalidPath;
    const canon = try mount_mod.normalizePath(cwd, raw, buf);
    if (path.len != raw.len) {
        const dir = try mount_mod.lookupCanonical(canon);
        defer dir.release();
        if (dir.kind != .directory) return error.NotADirectory;
    }
    return canon;
}

/// Resolve both parents before asking the filesystem to publish a move.
pub fn rename(cwd: []const u8, old: []const u8, new: []const u8, exclusive: bool) VfsError!void {
    var a: [256]u8 = undefined;
    var b: [256]u8 = undefined;
    const source = try movePath(cwd, old, &a);
    const dest = try movePath(cwd, new, &b);
    try mount_mod.checkMove(source, dest);
    const from = try mount_mod.lookupParentCanonical(source);
    defer from.parent.release();
    const to = try mount_mod.lookupParentCanonical(dest);
    defer to.parent.release();
    const move = from.parent.ops.rename orelse return if (from.parent.ops.create == null) error.ReadOnlyFs else error.NotSupported;
    if (from.parent.ops != to.parent.ops) return error.CrossDevice;
    try move(from.parent, from.leaf_name, to.parent, to.leaf_name, exclusive);
}

/// Returns true if `path` exists in the VFS.
pub fn exists(path: []const u8) bool {
    _ = statPath("/", path) catch return false;
    return true;
}

/// Reads an entire regular file at `raw_path` into a newly allocated buffer owned by `allocator`.
pub fn readFileAlloc(allocator: mem.Allocator, cwd: []const u8, raw_path: []const u8) VfsError![]u8 {
    const file = try open(cwd, raw_path, posix_abi.O_RDONLY, 0);
    defer file.release();

    const st = file.stat();
    if (st.kind != .file) return error.IsADirectory;
    const size: usize = @intCast(st.size);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);

    var total: usize = 0;
    while (total < size) {
        const n = try file.read(buf[total..]);
        if (n == 0) break;
        total += n;
    }
    return buf[0..total];
}

/// Creates a connected POSIX anonymous pipe pair.
pub fn createPipe(extra_flags: u32) error{OutOfMemory}!pipe.PipePair {
    return pipe.createPair(mm_slab.allocator(), extra_flags);
}
