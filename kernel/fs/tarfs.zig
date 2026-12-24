//! Read-only USTAR Initrd filesystem (`tarfs`) powered by freestanding `std.tar.Iterator`.
//!
//! Indexes the Limine-loaded USTAR Initrd archive in place at mount time without
//! duplicating file payloads: every regular file node references its exact
//! zero-copy byte slice inside the HHDM-mapped initrd memory image.

const std = @import("std");
const mem = std.mem;
const mm_vmo = @import("../memory/vmo.zig");
const vnode_mod = @import("vfs/vnode.zig");

const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const DirEntry = vnode_mod.DirEntry;
const NodeStat = vnode_mod.NodeStat;

const TarChild = struct {
    name: []u8,
    node: *TarNode,
};

const TarNode = struct {
    target: @import("events/notify_state.zig").Target = .{},
    vnode: Vnode,
    allocator: mem.Allocator,
    /// Zero-copy slice into the Limine Initrd archive for regular files.
    data: []const u8 = &.{},
    /// Child entries for directories.
    // Borrowed from the immutable archive tree for its mounted lifetime.
    parent: ?*TarNode = null,
    name: []const u8 = "",
    children: std.ArrayList(TarChild) = .empty,

    fn fromVnode(v: *Vnode) *TarNode {
        return @fieldParentPtr("vnode", v);
    }
};

const tar_vnode_ops = VnodeOps{
    .read = tarRead,
    .lookup = tarLookup,
    .parent = tarParent,
    .readdir = tarReaddir,
    .stat = tarStat,
    .asVmo = tarAsVmo,
    .destroy = tarDestroy,
};

/// Mounts a read-only `tarfs` root directory over `archive_bytes` (valid for kernel lifetime).
pub fn mountFromBytes(allocator: mem.Allocator, archive_bytes: []const u8) VfsError!*Vnode {
    const root = try createTarNode(allocator, .directory, 0o755, &.{});
    errdefer root.vnode.release();

    if (archive_bytes.len == 0) return &root.vnode;

    var fixed_reader: std.Io.Reader = .fixed(@constCast(archive_bytes));
    var name_buf: [256]u8 = undefined;
    var link_buf: [256]u8 = undefined;
    var it: std.tar.Iterator = .init(&fixed_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    while (it.next() catch return error.InvalidPath) |entry| {
        const clean_name = trimSlashes(entry.name);
        if (clean_name.len == 0) continue;

        const data_offset = fixed_reader.seek;
        const size: usize = @intCast(entry.size);
        const payload: []const u8 = if (entry.kind == .file and data_offset + size <= archive_bytes.len)
            archive_bytes[data_offset .. data_offset + size]
        else
            &.{};

        switch (entry.kind) {
            .directory => {
                _ = try ensureDirPath(allocator, root, clean_name);
            },
            .file => {
                try insertFile(allocator, root, clean_name, entry.mode, payload);
            },
            .sym_link => {},
        }
    }

    return &root.vnode;
}

fn createTarNode(allocator: mem.Allocator, kind: vnode_mod.NodeKind, mode: u32, data: []const u8) VfsError!*TarNode {
    const node = try allocator.create(TarNode);
    node.* = .{
        .vnode = Vnode.init(kind, mode, &tar_vnode_ops),
        .allocator = allocator,
        .data = data,
    };
    node.vnode.notify_target = &node.target;
    return node;
}

fn ensureDirPath(allocator: mem.Allocator, root: *TarNode, rel_path: []const u8) VfsError!*TarNode {
    var cur = root;
    var comp_it = mem.splitScalar(u8, rel_path, '/');
    while (comp_it.next()) |comp| {
        if (comp.len == 0 or mem.eql(u8, comp, ".")) continue;
        if (findChild(cur, comp)) |existing| {
            if (existing.vnode.kind != .directory) return error.NotADirectory;
            cur = existing;
        } else {
            const child = try createTarNode(allocator, .directory, 0o755, &.{});
            errdefer child.vnode.release();
            const owned_name = try allocator.dupe(u8, comp);
            errdefer allocator.free(owned_name);
            child.parent = cur;
            child.name = owned_name;
            if (comp.len <= child.target.name_buf.len) child.target.bind(cur.vnode.ino, comp);
            try cur.children.append(allocator, .{ .name = owned_name, .node = child });
            cur = child;
        }
    }
    return cur;
}

fn insertFile(
    allocator: mem.Allocator,
    root: *TarNode,
    rel_path: []const u8,
    mode: u32,
    data: []const u8,
) VfsError!void {
    const slash = mem.lastIndexOfScalar(u8, rel_path, '/');
    const parent = if (slash) |idx|
        try ensureDirPath(allocator, root, rel_path[0..idx])
    else
        root;
    const base_name = if (slash) |idx| rel_path[idx + 1 ..] else rel_path;
    if (base_name.len == 0) return;

    if (findChild(parent, base_name)) |existing| {
        existing.data = data;
        existing.vnode.mode = if (mode != 0) mode else 0o644;
        return;
    }

    const file_mode = if (mode != 0) mode else 0o644;
    const node = try createTarNode(allocator, .file, file_mode, data);
    errdefer node.vnode.release();
    const owned_name = try allocator.dupe(u8, base_name);
    errdefer allocator.free(owned_name);
    // Reverse walks need the same immutable ancestry for files and directories.
    node.parent = parent;
    node.name = owned_name;
    if (base_name.len <= node.target.name_buf.len) node.target.bind(parent.vnode.ino, base_name);
    try parent.children.append(allocator, .{ .name = owned_name, .node = node });
}

fn findChild(dir: *const TarNode, name: []const u8) ?*TarNode {
    for (dir.children.items) |entry| {
        if (mem.eql(u8, entry.name, name)) return entry.node;
    }
    return null;
}

fn trimSlashes(path: []const u8) []const u8 {
    var s = path;
    while (s.len > 0 and (s[0] == '/' or (s.len >= 2 and s[0] == '.' and s[1] == '/'))) {
        if (s[0] == '/') {
            s = s[1..];
        } else {
            s = s[2..];
        }
    }
    while (s.len > 0 and s[s.len - 1] == '/') {
        s = s[0 .. s.len - 1];
    }
    return s;
}

fn tarRead(v: *Vnode, offset: u64, buf: []u8) VfsError!usize {
    const node = TarNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;
    if (offset >= node.data.len) return 0;
    const off: usize = @intCast(offset);
    const avail = node.data.len - off;
    const n = @min(avail, buf.len);
    @memcpy(buf[0..n], node.data[off .. off + n]);
    return n;
}

fn tarParent(v: *Vnode, entry: ?*DirEntry) VfsError!*Vnode {
    const self = TarNode.fromVnode(v);
    const parent = self.parent orelse return error.NotFound;
    if (entry) |out| out.* = DirEntry.init(v.ino, v.kind, self.name);
    parent.vnode.retain();
    return &parent.vnode;
}

fn tarLookup(dir_v: *Vnode, name: []const u8) VfsError!*Vnode {
    const dir = TarNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;
    const child = findChild(dir, name) orelse return error.NotFound;
    child.vnode.retain();
    return &child.vnode;
}

fn tarReaddir(dir_v: *Vnode, index: usize) VfsError!?DirEntry {
    const dir = TarNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;
    if (index >= dir.children.items.len) return null;
    const child = dir.children.items[index];
    return DirEntry.init(child.node.vnode.ino, child.node.vnode.kind, child.name);
}

fn tarStat(v: *Vnode) NodeStat {
    const node = TarNode.fromVnode(v);
    return .{
        .ino = v.ino,
        .kind = v.kind,
        .mode = v.mode,
        .size = node.data.len,
    };
}

fn tarAsVmo(v: *Vnode, allocator: mem.Allocator) VfsError!*mm_vmo.VmObject {
    const node = TarNode.fromVnode(v);
    if (v.kind != .file) return error.NotSupported;
    const size = @max(node.data.len, mm_vmo.page_size);
    const vmo = mm_vmo.VmObject.createAnonymous(allocator, size) catch return error.OutOfMemory;
    errdefer vmo.release();
    if (node.data.len > 0) {
        vmo.writeBytes(0, node.data) catch return error.OutOfMemory;
    }
    return vmo;
}

fn tarDestroy(v: *Vnode) void {
    const node = TarNode.fromVnode(v);
    const alloc = node.allocator;
    for (node.children.items) |child| {
        alloc.free(child.name);
        child.node.vnode.release();
    }
    node.children.deinit(alloc);
    alloc.destroy(node);
}
