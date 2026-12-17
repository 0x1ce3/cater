//! Writable in-memory filesystem (`ramfs`) mounted at `/tmp`.
//!
//! Stores directories and dynamically resizable byte-buffer files in Cater's
//! kernel slab heap. Protected by a Rank-3 `IrqSpinLock` (`.object_handle`)
//! with zero blocking I/O inside critical sections (`Rank 3 < Rank 5 slab`).

const std = @import("std");
const mem = std.mem;
const mm_vmo = @import("../../mm/vmo.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const vnode_mod = @import("vnode.zig");

const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const DirEntry = vnode_mod.DirEntry;
const NodeStat = vnode_mod.NodeStat;

const RamChild = struct {
    name: []u8,
    node: *RamNode,
};

const RamNode = struct {
    vnode: Vnode,
    allocator: mem.Allocator,
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    data: std.ArrayList(u8) = .empty,
    children: std.ArrayList(RamChild) = .empty,

    fn fromVnode(v: *Vnode) *RamNode {
        return @fieldParentPtr("vnode", v);
    }
};

const ram_vnode_ops = VnodeOps{
    .read = ramRead,
    .write = ramWrite,
    .lookup = ramLookup,
    .readdir = ramReaddir,
    .create = ramCreate,
    .mkdir = ramMkdir,
    .unlink = ramUnlink,
    .truncate = ramTruncate,
    .stat = ramStat,
    .asVmo = ramAsVmo,
    .destroy = ramDestroy,
};

/// Creates a fresh empty writable `ramfs` root directory.
pub fn createRoot(allocator: mem.Allocator) VfsError!*Vnode {
    const root = try createRamNode(allocator, .directory, 0o777);
    return &root.vnode;
}

fn createRamNode(allocator: mem.Allocator, kind: vnode_mod.NodeKind, mode: u32) VfsError!*RamNode {
    const node = try allocator.create(RamNode);
    node.* = .{
        .vnode = Vnode.init(kind, mode, &ram_vnode_ops),
        .allocator = allocator,
    };
    return node;
}

fn ramRead(v: *Vnode, offset: u64, buf: []u8) VfsError!usize {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    if (offset >= node.data.items.len) return 0;
    const off: usize = @intCast(offset);
    const n = @min(node.data.items.len - off, buf.len);
    @memcpy(buf[0..n], node.data.items[off .. off + n]);
    return n;
}

fn ramWrite(v: *Vnode, offset: u64, src: []const u8) VfsError!usize {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;
    if (src.len == 0) return 0;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    const off: usize = @intCast(offset);
    const end = std.math.add(usize, off, src.len) catch return error.OutOfMemory;
    if (end > node.data.items.len) {
        const old_len = node.data.items.len;
        try node.data.resize(node.allocator, end);
        if (off > old_len) {
            @memset(node.data.items[old_len..off], 0);
        }
    }
    @memcpy(node.data.items[off..end], src);
    return src.len;
}

fn ramTruncate(v: *Vnode, new_size: u64) VfsError!void {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    const target: usize = @intCast(new_size);
    const old_len = node.data.items.len;
    try node.data.resize(node.allocator, target);
    if (target > old_len) {
        @memset(node.data.items[old_len..target], 0);
    }
}

fn ramLookup(dir_v: *Vnode, name: []const u8) VfsError!*Vnode {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;

    const guard = dir.lock.lock();
    defer dir.lock.unlock(guard);

    for (dir.children.items) |entry| {
        if (mem.eql(u8, entry.name, name)) {
            entry.node.vnode.retain();
            return &entry.node.vnode;
        }
    }
    return error.NotFound;
}

fn ramReaddir(dir_v: *Vnode, index: usize) VfsError!?DirEntry {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;

    const guard = dir.lock.lock();
    defer dir.lock.unlock(guard);

    if (index >= dir.children.items.len) return null;
    const entry = dir.children.items[index];
    return DirEntry.init(entry.node.vnode.ino, entry.node.vnode.kind, entry.name);
}

fn ramCreate(dir_v: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    return ramCreateChild(dir_v, name, .file, if (mode != 0) mode else 0o644);
}

fn ramMkdir(dir_v: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    return ramCreateChild(dir_v, name, .directory, if (mode != 0) mode else 0o755);
}

fn ramCreateChild(dir_v: *Vnode, name: []const u8, kind: vnode_mod.NodeKind, mode: u32) VfsError!*Vnode {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;
    if (name.len == 0 or name.len > 127) return error.NameTooLong;

    const guard = dir.lock.lock();
    defer dir.lock.unlock(guard);

    for (dir.children.items) |entry| {
        if (mem.eql(u8, entry.name, name)) return error.AlreadyExists;
    }

    const child = try createRamNode(dir.allocator, kind, mode);
    errdefer child.vnode.release();
    const owned_name = try dir.allocator.dupe(u8, name);
    errdefer dir.allocator.free(owned_name);

    try dir.children.append(dir.allocator, .{ .name = owned_name, .node = child });
    // Directory owns 1 ref, caller receives a second retained ref.
    child.vnode.retain();
    return &child.vnode;
}

fn ramUnlink(dir_v: *Vnode, name: []const u8, is_dir: bool) VfsError!void {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;

    var removed_node: ?*RamNode = null;
    var removed_name: []u8 = &.{};

    {
        const guard = dir.lock.lock();
        defer dir.lock.unlock(guard);

        for (dir.children.items, 0..) |entry, idx| {
            if (!mem.eql(u8, entry.name, name)) continue;
            if (is_dir) {
                if (entry.node.vnode.kind != .directory) return error.NotADirectory;
                const child_guard = entry.node.lock.lock();
                const empty = entry.node.children.items.len == 0;
                entry.node.lock.unlock(child_guard);
                if (!empty) return error.NotEmpty;
            } else {
                if (entry.node.vnode.kind == .directory) return error.IsADirectory;
            }
            removed_name = entry.name;
            removed_node = entry.node;
            _ = dir.children.swapRemove(idx);
            break;
        }
    }

    const target = removed_node orelse return error.NotFound;
    dir.allocator.free(removed_name);
    target.vnode.release();
}

fn ramStat(v: *Vnode) NodeStat {
    const node = RamNode.fromVnode(v);
    const guard = node.lock.lock();
    defer node.lock.unlock(guard);
    return .{
        .ino = v.ino,
        .kind = v.kind,
        .mode = v.mode,
        .size = node.data.items.len,
    };
}

fn ramAsVmo(v: *Vnode, allocator: mem.Allocator) VfsError!*mm_vmo.VmObject {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.NotSupported;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    const size = @max(node.data.items.len, mm_vmo.page_size);
    const vmo = mm_vmo.VmObject.createAnonymous(allocator, size) catch return error.OutOfMemory;
    errdefer vmo.release();
    if (node.data.items.len > 0) {
        vmo.writeBytes(0, node.data.items) catch return error.OutOfMemory;
    }
    return vmo;
}

fn ramDestroy(v: *Vnode) void {
    const node = RamNode.fromVnode(v);
    const alloc = node.allocator;
    node.data.deinit(alloc);
    for (node.children.items) |child| {
        alloc.free(child.name);
        child.node.vnode.release();
    }
    node.children.deinit(alloc);
    alloc.destroy(node);
}
