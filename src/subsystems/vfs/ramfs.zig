//! Layer 3 writable in-memory filesystem (`ramfs`) mounted at `/tmp`.
//!
//! Stores directories and dynamically resizable byte-buffer files in Cater's
//! kernel slab heap. One rank-3 lock protects directory links and moves.
//! Each file has a separate rank-3 data lock. Neither lock nests the other.

const std = @import("std");
const notify = @import("notify.zig");
const event = @import("../../abi/inotify.zig");
const mem = std.mem;
const mm_vmo = @import("../../mm/vmo.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const vnode_mod = @import("vnode.zig");

const fields = @import("timestamps.zig");
const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const DirEntry = vnode_mod.DirEntry;
const NodeStat = vnode_mod.NodeStat;

var tree_lock = spinlock.IrqSpinLock.init(.object_handle);

const RamChild = struct {
    name: []u8,
    node: *RamNode,
};

const RamNode = struct {
    target: @import("notify_state.zig").Target = .{},
    vnode: Vnode,
    allocator: mem.Allocator,
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    // The tree lock owns directory times and link changes. The per-node
    // lock owns data and all other times for files and socket inodes.
    times: fields.Times,
    link_change: fields.Stamp = .{},
    data: std.ArrayList(u8) = .empty,
    parent: ?*RamNode = null,
    name: []const u8 = "",
    children: std.ArrayList(RamChild) = .empty,
    // The tree lock owns the primary name and all other live aliases.
    // Each directory owns its own name buffer and one vnode reference.
    aliases: std.ArrayList(Name) = .empty,

    const Name = struct { parent: *RamNode, text: []const u8 };

    fn aliasIndex(self: *RamNode, name: []const u8) usize {
        for (self.aliases.items, 0..) |other, i| {
            if (other.text.ptr == name.ptr) return i;
        }
        unreachable;
    }

    fn detach(self: *RamNode, name: []const u8) void {
        if (self.name.ptr != name.ptr) {
            _ = self.aliases.swapRemove(self.aliasIndex(name));
        } else if (self.aliases.pop()) |next| {
            self.parent = next.parent;
            self.name = next.text;
            notify.rebind(&self.target, next.parent.vnode.ino, next.text);
        } else {
            self.parent = null;
            self.name = "";
        }
    }

    fn move(self: *RamNode, old: []const u8, to: *RamNode, new: []const u8) void {
        if (self.name.ptr != old.ptr) {
            self.aliases.items[self.aliasIndex(old)] = .{ .parent = self.parent.?, .text = self.name };
        }
        self.parent = to;
        self.name = new;
    }

    fn fromVnode(v: *Vnode) *RamNode {
        return @fieldParentPtr("vnode", v);
    }
};

const ram_vnode_ops = VnodeOps{
    .owner_access = true,
    .link = ramLink,
    .symlink = ramSymlink,
    .readlink = ramReadlink,
    .chmod = ramChmod,
    .read = ramRead,
    .write = ramWrite,
    .append = ramAppend,
    .lookup = ramLookup,
    .parent = ramParent,
    .rename = ramRename,
    .readdir = ramReaddir,
    .create = ramCreate,
    .create_socket = ramSocket,
    .mkdir = ramMkdir,
    .unlink = ramUnlink,
    .unlink_socket = ramUnlinkSocket,
    .truncate = ramTruncate,
    .set_times = ramSetTimes,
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
        .times = fields.Times.create(vnode_mod.now()),
        .allocator = allocator,
    };
    node.vnode.notify_target = &node.target;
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
    if (n != 0) node.times.read(vnode_mod.now());
    return n;
}

fn ramWrite(v: *Vnode, offset: u64, src: []const u8) VfsError!usize {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;
    if (src.len == 0) return 0;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    return writeLocked(node, @intCast(offset), src);
}

fn ramAppend(v: *Vnode, src: []const u8, ceiling: u64) VfsError!vnode_mod.Appended {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;
    const guard = node.lock.lock();
    defer node.lock.unlock(guard);
    const off = node.data.items.len;
    const allowed = try vnode_mod.writePrefix(off, src.len, ceiling);
    const n = try writeLocked(node, off, src[0..allowed]);
    return .{ .end = off + n, .count = n };
}

fn writeLocked(node: *RamNode, off: usize, src: []const u8) VfsError!usize {
    const end = std.math.add(usize, off, src.len) catch return error.OutOfMemory;
    if (end > node.data.items.len) {
        const old_len = node.data.items.len;
        try node.data.resize(node.allocator, end);
        if (off > old_len) {
            @memset(node.data.items[old_len..off], 0);
        }
    }
    @memcpy(node.data.items[off..end], src);
    if (src.len != 0) node.times.write(vnode_mod.now());
    return src.len;
}

fn ramTruncate(v: *Vnode, new_size: u64, ceiling: u64) VfsError!void {
    const node = RamNode.fromVnode(v);
    if (v.kind != .file) return error.IsADirectory;

    const guard = node.lock.lock();
    defer node.lock.unlock(guard);

    try vnode_mod.checkResize(node.data.items.len, new_size, ceiling);
    const target: usize = @intCast(new_size);
    const old_len = node.data.items.len;
    try node.data.resize(node.allocator, target);
    if (old_len != target) node.times.write(vnode_mod.now());
    if (target > old_len) {
        @memset(node.data.items[old_len..target], 0);
    }
    notify.activity(v, event.IN_MODIFY);
}

fn ramParent(v: *Vnode, entry: ?*DirEntry) VfsError!*Vnode {
    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);
    const self = RamNode.fromVnode(v);
    const parent = self.parent orelse return error.NotFound;
    if (entry) |out| out.* = DirEntry.init(v.ino, v.kind, self.name);
    parent.vnode.retain();
    return &parent.vnode;
}

fn childIndex(dir: *RamNode, name: []const u8) ?usize {
    for (dir.children.items, 0..) |entry, i| {
        if (mem.eql(u8, entry.name, name)) return i;
    }
    return null;
}

fn ramRename(from_v: *Vnode, old: []const u8, to_v: *Vnode, name: []const u8, exclusive: bool) VfsError!void {
    if (name.len > 128) return error.NameTooLong;
    const from = RamNode.fromVnode(from_v);
    const to = RamNode.fromVnode(to_v);
    var victim: ?RamChild = null;
    defer if (victim) |target| {
        to.allocator.free(target.name);
        target.node.vnode.release();
    };
    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);
    const index = childIndex(from, old) orelse return error.NotFound;
    const source = from.children.items[index];
    const dest = childIndex(to, name);
    if (dest != null and exclusive) return error.AlreadyExists;
    if (from == to and dest == index) return;
    var ancestor: ?*RamNode = to;
    while (ancestor) |dir| : (ancestor = dir.parent) {
        if (dir == source.node) return error.InvalidPath;
    }
    if (dest) |i| {
        const target = to.children.items[i].node;
        if (target == source.node) return;
        if (target.vnode.kind == .directory) {
            if (source.node.vnode.kind != .directory) return error.IsADirectory;
            if (target.children.items.len != 0) return error.NotEmpty;
            if (target.vnode.ref_count.load(.acquire) != 1) return error.Busy;
        } else if (source.node.vnode.kind == .directory) return error.NotADirectory;
    } else if (from != to) try to.children.ensureUnusedCapacity(to.allocator, 1);
    const owned = try to.allocator.dupe(u8, name);
    const moved = RamChild{ .name = owned, .node = source.node };
    if (dest) |i| {
        victim = to.children.items[i];
        victim.?.node.detach(victim.?.name);
        to.children.items[i] = moved;
        _ = from.children.orderedRemove(index);
    } else if (from == to) {
        from.children.items[index] = moved;
    } else {
        _ = from.children.orderedRemove(index);
        to.children.appendAssumeCapacity(moved);
    }
    source.node.move(source.name, to, owned);
    const now = vnode_mod.now();
    from.times.write(now);
    if (from != to) to.times.write(now);
    source.node.link_change = now;
    if (victim) |old_target| old_target.node.link_change = now;
    notify.moved(&source.node.target, source.node.vnode.ino, source.node.vnode.kind == .directory, from_v.ino, source.name, to_v.ino, owned, if (victim) |previous| .{
        .ino = previous.node.vnode.ino,
        .is_dir = previous.node.vnode.kind == .directory,
        .retained = &previous.node.target,
        .linked = previous.node.parent != null,
    } else null);
    from.allocator.free(source.name);
    _ = vnode_mod.move_generation.fetchAdd(1, .release);
}

fn ramLookup(dir_v: *Vnode, name: []const u8) VfsError!*Vnode {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;

    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);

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

    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);

    if (index >= dir.children.items.len) return null;
    if (index == 0) dir.times.read(vnode_mod.now());
    const entry = dir.children.items[index];
    return DirEntry.init(entry.node.vnode.ino, entry.node.vnode.kind, entry.name);
}

fn ramCreate(dir_v: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    return ramCreateChild(dir_v, name, .file, mode, "");
}

fn ramSocket(dir_v: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    return ramCreateChild(dir_v, name, .socket, mode, "");
}

fn ramMkdir(dir_v: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    return ramCreateChild(dir_v, name, .directory, mode, "");
}

fn ramChmod(v: *Vnode, mode: u32) VfsError!void {
    if (v.kind == .symlink) return error.NotSupported;
    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);
    v.mode = mode & 0o7777;
    RamNode.fromVnode(v).link_change = vnode_mod.now();
    notify.activity(v, event.IN_ATTRIB);
}

fn ramLink(dir_v: *Vnode, name: []const u8, src: *Vnode) VfsError!void {
    if (src.ops != &ram_vnode_ops) return error.CrossDevice;
    if (src.kind != .file and src.kind != .symlink) return error.NotSupported;
    if (name.len == 0 or name.len > 128) return error.NameTooLong;
    const dir = RamNode.fromVnode(dir_v);
    const node = RamNode.fromVnode(src);
    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);
    if (node.parent == null) return error.NotFound;
    if (childIndex(dir, name) != null) return error.AlreadyExists;
    try node.aliases.ensureUnusedCapacity(node.allocator, 1);
    try dir.children.ensureUnusedCapacity(dir.allocator, 1);
    const owned = try dir.allocator.dupe(u8, name);
    src.retain();
    node.aliases.appendAssumeCapacity(.{ .parent = dir, .text = owned });
    dir.children.appendAssumeCapacity(.{ .name = owned, .node = node });
    node.link_change = vnode_mod.now();
    dir.times.write(node.link_change);
    notify.created(dir_v.ino, name, false);
    notify.activity(src, event.IN_ATTRIB);
}

fn ramSymlink(dir: *Vnode, name: []const u8, target: []const u8) VfsError!void {
    if (target.len == 0 or target.len >= 4096) return error.InvalidPath;
    const child = try ramCreateChild(dir, name, .symlink, 0o777, target);
    child.release();
}

fn ramReadlink(v: *Vnode, dst: []u8) VfsError![]const u8 {
    if (v.kind != .symlink) return error.InvalidPath;
    // Link text is immutable from namespace publication until final release.
    const data = RamNode.fromVnode(v).data.items;
    const n = @min(data.len, dst.len);
    @memcpy(dst[0..n], data[0..n]);
    return dst[0..n];
}

fn ramCreateChild(dir_v: *Vnode, name: []const u8, kind: vnode_mod.NodeKind, mode: u32, text: []const u8) VfsError!*Vnode {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;
    if (name.len == 0 or name.len > 128) return error.NameTooLong;

    const guard = tree_lock.lock();
    defer tree_lock.unlock(guard);

    for (dir.children.items) |entry| {
        if (mem.eql(u8, entry.name, name)) return error.AlreadyExists;
    }

    const child = try createRamNode(dir.allocator, kind, mode);
    errdefer child.vnode.release();
    try child.data.appendSlice(dir.allocator, text);
    const owned_name = try dir.allocator.dupe(u8, name);
    errdefer dir.allocator.free(owned_name);

    try dir.children.append(dir.allocator, .{ .name = owned_name, .node = child });
    child.parent = dir;
    child.name = owned_name;
    child.target.bind(dir_v.ino, owned_name);
    notify.created(dir_v.ino, owned_name, kind == .directory);
    dir.times.write(vnode_mod.now());
    // Directory owns 1 ref, caller receives a second retained ref.
    child.vnode.retain();
    return &child.vnode;
}

fn ramUnlinkSocket(dir: *Vnode, name: []const u8, inode: u64) VfsError!void {
    return unlinkChild(dir, name, false, inode);
}

fn ramUnlink(dir: *Vnode, name: []const u8, is_dir: bool) VfsError!void {
    return unlinkChild(dir, name, is_dir, null);
}

fn unlinkChild(dir_v: *Vnode, name: []const u8, is_dir: bool, socket_inode: ?u64) VfsError!void {
    const dir = RamNode.fromVnode(dir_v);
    if (dir_v.kind != .directory) return error.NotADirectory;

    var removed_node: ?*RamNode = null;
    var removed_name: []u8 = &.{};

    {
        const guard = tree_lock.lock();
        defer tree_lock.unlock(guard);

        for (dir.children.items, 0..) |entry, idx| {
            if (!mem.eql(u8, entry.name, name)) continue;
            if (socket_inode) |ino| {
                if (entry.node.vnode.kind != .socket or entry.node.vnode.ino != ino) return error.NotFound;
            }
            if (is_dir) {
                if (entry.node.vnode.kind != .directory) return error.NotADirectory;
                if (entry.node.children.items.len != 0) return error.NotEmpty;
                if (entry.node.vnode.ref_count.load(.acquire) != 1) return error.Busy;
            } else {
                if (entry.node.vnode.kind == .directory) return error.IsADirectory;
            }
            entry.node.detach(entry.name);
            removed_name = entry.name;
            removed_node = entry.node;
            const now = vnode_mod.now();
            entry.node.link_change = now;
            dir.times.write(now);
            notify.removed(dir_v.ino, entry.name, .{
                .ino = entry.node.vnode.ino,
                .is_dir = is_dir,
                .retained = &entry.node.target,
                .linked = entry.node.parent != null,
            });
            _ = dir.children.swapRemove(idx);
            break;
        }
    }

    const target = removed_node orelse return error.NotFound;
    dir.allocator.free(removed_name);
    target.vnode.release();
}

fn ramSetTimes(v: *Vnode, change: fields.Update) VfsError!void {
    const node = RamNode.fromVnode(v);
    const lock = if (v.kind == .directory) &tree_lock else &node.lock;
    const guard = lock.lock();
    defer lock.unlock(guard);
    node.times.apply(change, vnode_mod.now());
    if (!change.omitted()) notify.activity(v, event.IN_ATTRIB);
}

fn ramStat(v: *Vnode) NodeStat {
    const node = RamNode.fromVnode(v);
    var result = NodeStat{ .ino = v.ino, .kind = v.kind, .mode = 0, .size = 0 };
    // Like Linux stat, a concurrent rename can fall between the link and
    // data observations. Never take both rank-3 locks at the same time.
    const link_change = blk: {
        const guard = tree_lock.lock();
        defer tree_lock.unlock(guard);
        result.mode = v.mode;
        if (v.kind == .directory) {
            result.times = node.times;
            result.links = 2;
            for (node.children.items) |entry| {
                if (entry.node.vnode.kind == .directory) result.links += 1;
            }
        } else {
            result.links = if (node.parent == null) 0 else @intCast(1 + node.aliases.items.len);
        }
        break :blk node.link_change;
    };
    if (v.kind != .directory) {
        const guard = node.lock.lock();
        defer node.lock.unlock(guard);
        result.size = node.data.items.len;
        result.times = node.times;
    }
    if (link_change.after(result.times.change)) result.times.change = link_change;
    return result;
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
        node.times.read(vnode_mod.now());
    }
    return vmo;
}

fn ramDestroy(v: *Vnode) void {
    notify.retired(v);
    const node = RamNode.fromVnode(v);
    const alloc = node.allocator;
    node.data.deinit(alloc);
    node.aliases.deinit(alloc);
    for (node.children.items) |child| {
        alloc.free(child.name);
        child.node.vnode.release();
    }
    node.children.deinit(alloc);
    alloc.destroy(node);
}
