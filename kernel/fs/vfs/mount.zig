//! Layer 3 VFS component walker. Mounts are installed during boot and
//! immutable once userspace starts. Each step pins its next directory
//! before dropping the previous one, including when crossing a mount.

const std = @import("std");
const mem = std.mem;
const vnode_mod = @import("vnode.zig");

const Vnode = vnode_mod.Vnode;
const VfsError = vnode_mod.VfsError;

const max_mounts: usize = 8;

/// Single registered mount entry binding a canonical mountpoint path to its root `Vnode`.
const MountEntry = struct {
    prefix_buf: [64]u8 = @splat(0),
    prefix_len: usize = 0,
    root: ?*Vnode = null,
    parent: ?*Vnode = null,
    leaf_start: usize = 0,

    fn prefix(self: *const MountEntry) []const u8 {
        return self.prefix_buf[0..self.prefix_len];
    }
};

/// Result of resolving a canonical path to its parent directory and final leaf component.
pub const ParentLookup = struct {
    parent: *Vnode,
    leaf_name: []const u8,
};

var mounts: [max_mounts]MountEntry = @splat(.{});
var mount_count: usize = 0;

/// Registers a filesystem root `Vnode` at canonical mountpoint `mount_path` (e.g. `"/"`, `"/tmp"`, `"/dev"`).
pub fn mount(mount_path: []const u8, root: *Vnode) VfsError!void {
    if (mount_path.len == 0 or mount_path[0] != '/' or mount_path.len > 64) {
        return error.InvalidPath;
    }

    for (mounts[0..mount_count]) |*m| {
        if (mem.eql(u8, m.prefix(), mount_path)) return error.AlreadyExists;
    }
    if (mount_count >= max_mounts) return error.OutOfMemory;
    const slash = mem.lastIndexOfScalar(u8, mount_path, '/').?;
    const parent = if (mount_path.len == 1) null else try resolve(null, mount_path[0 .. slash + 1]);
    root.retain();
    var entry = MountEntry{
        .parent = parent,
        .leaf_start = slash + 1,
        .prefix_len = mount_path.len,
        .root = root,
    };
    @memcpy(entry.prefix_buf[0..mount_path.len], mount_path);
    mounts[mount_count] = entry;
    mount_count += 1;
}

fn retained(node: *Vnode) *Vnode {
    node.retain();
    return node;
}

fn rootNode() VfsError!*Vnode {
    if (mount_count == 0) return error.NotFound;
    return mounts[0].root.?;
}

fn mountedChild(parent: *Vnode, leaf: []const u8) ?*Vnode {
    for (mounts[0..mount_count]) |*m| {
        const dir = m.parent orelse continue;
        if (dir.ino == parent.ino and mem.eql(u8, m.prefix()[m.leaf_start..], leaf)) return m.root;
    }
    return null;
}

/// The namespace has one inode domain. Replace a covered mountpoint in a
/// directory listing with the identity that lookup and stat will return.
pub fn visibleEntry(parent: *Vnode, entry: *vnode_mod.DirEntry) void {
    if (mem.eql(u8, entry.name(), "..")) {
        for (mounts[0..mount_count]) |*m| {
            if (m.root.?.ino == parent.ino) entry.ino = (m.parent orelse parent).ino;
        }
        return;
    }
    const mounted = mountedChild(parent, entry.name()) orelse return;
    entry.ino = mounted.ino;
    entry.kind = mounted.kind;
}

fn ascend(node: *Vnode, entry: ?*vnode_mod.DirEntry) VfsError!*Vnode {
    for (mounts[0..mount_count]) |*m| {
        // A per-open directory snapshot shares its mount root's inode.
        if (node.ino != m.root.?.ino) continue;
        const parent = m.parent orelse return retained(node);
        if (entry) |out| out.* = vnode_mod.DirEntry.init(node.ino, .directory, m.prefix()[m.leaf_start..]);
        return retained(parent);
    }
    const up = node.ops.parent orelse return error.NotFound;
    return up(node, entry);
}

/// Resolve one component against a retained directory. A missing or
/// non-directory prefix cannot disappear through lexical cancellation.
pub fn child(parent: *Vnode, leaf: []const u8) VfsError!*Vnode {
    if (parent.kind != .directory) return error.NotADirectory;
    try parent.require(1);
    if (leaf.len > 128) return error.NameTooLong;
    if (mem.eql(u8, leaf, ".")) return retained(parent);
    if (mem.eql(u8, leaf, "..")) return ascend(parent, null);
    if (mountedChild(parent, leaf)) |node| return retained(node);
    const lookup = parent.ops.lookup orelse return error.NotSupported;
    return lookup(parent, leaf);
}

/// Null denotes the namespace root. Absolute inputs ignore the supplied base.
pub fn resolve(base: ?*Vnode, path: []const u8) VfsError!*Vnode {
    return resolveFinal(base, path, true);
}

/// Intermediate links and a trailing slash always require a target.
/// readlinkat and lstat can retain the final link itself. Each transition
/// pins its successor before releasing the previous node.
pub fn resolveFinal(base: ?*Vnode, path: []const u8, follow_final: bool) VfsError!*Vnode {
    return walk(base, path, follow_final, null);
}

/// Resolve and optionally create the final target of a dangling link.
pub const Creation = struct {
    mode: u32,
    exclusive: bool,
    created: bool = false,
};

/// Resolve text links relative to their containing directory. Procfs
/// can instead supply a retained target directly. All hops share one
/// bound and the two alternating buffers keep kernel stack use constant.
pub fn walk(base: ?*Vnode, path: []const u8, follow_final: bool, creation: ?*Creation) VfsError!*Vnode {
    if (path.len == 0) return error.NotFound;
    const allocator = if (@import("builtin").is_test) std.testing.allocator else @import("../../memory/slab.zig").allocator();
    var workspace: ?*[2][4096]u8 = null;
    defer if (workspace) |buf| allocator.destroy(buf);
    var index: u1 = 0;
    var remaining: u8 = 40;
    var cur = retained(if (path[0] == '/') try rootNode() else base orelse try rootNode());
    errdefer cur.release();
    var todo = path;
    components: while (true) {
        const rest = mem.trimStart(u8, todo, "/");
        if (rest.len == 0) {
            if (todo.len != 0 and cur.kind != .directory) return error.NotADirectory;
            return cur;
        }
        const end = mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const leaf = rest[0..end];
        todo = rest[end..];
        var next = child(cur, leaf) catch |err| blk: {
            const create = creation orelse return err;
            if (err != error.NotFound or todo.len != 0 or mem.eql(u8, leaf, ".") or mem.eql(u8, leaf, "..")) return err;
            try cur.require(3);
            const make = cur.ops.create orelse return error.ReadOnlyFs;
            const made = make(cur, leaf, create.mode) catch |e| {
                if (e != error.AlreadyExists or create.exclusive) return e;
                break :blk try child(cur, leaf);
            };
            create.created = true;
            break :blk made;
        };
        errdefer next.release();
        while (next.kind == .symlink and (todo.len != 0 or follow_final)) {
            if (remaining == 0) return error.LinkLoop;
            remaining -= 1;
            if (next.ops.follow) |follow| {
                const target = try follow(next);
                next.release();
                next = target;
                continue;
            }
            const read = next.ops.readlink orelse return error.NotFound;
            if (workspace == null) workspace = try allocator.create([2][4096]u8);
            const buf = &workspace.?[index];
            index ^= 1;
            const target = try read(next, buf);
            if (target.len == 0) return error.NotFound;
            if (target.len + todo.len >= buf.len) return error.NameTooLong;
            if (target.ptr != buf.ptr) @memcpy(buf[0..target.len], target);
            @memcpy(buf[target.len..][0..todo.len], todo);
            todo = buf[0 .. target.len + todo.len];
            if (todo[0] == '/') {
                const root = retained(try rootNode());
                cur.release();
                cur = root;
            }
            next.release();
            continue :components;
        }
        cur.release();
        cur = next;
    }
}

fn splitLeaf(path: []const u8) VfsError!struct { prefix: []const u8, leaf: []const u8 } {
    if (path.len == 0) return error.NotFound;
    const clean = mem.trimEnd(u8, path, "/");
    if (clean.len == 0) return error.Busy;
    const start = if (mem.lastIndexOfScalar(u8, clean, '/')) |i| i + 1 else 0;
    const leaf = clean[start..];
    if (mem.eql(u8, leaf, ".") or mem.eql(u8, leaf, "..")) return error.InvalidPath;
    if (leaf.len > 128) return error.NameTooLong;
    return .{ .prefix = if (start == 0) "." else clean[0..start], .leaf = leaf };
}

/// Mutations cannot replace a mount point or interpret a final dot as a name.
pub fn mutationParent(base: ?*Vnode, raw: []const u8) VfsError!ParentLookup {
    const path = try splitLeaf(raw);
    const parent = try resolve(base, path.prefix);
    errdefer parent.release();
    if (parent.kind != .directory) return error.NotADirectory;
    if (mountedChild(parent, path.leaf) != null) return error.Busy;
    try parent.require(3);
    return .{ .parent = parent, .leaf_name = path.leaf };
}

fn buildPath(base: ?*Vnode, buf: []u8) VfsError![]const u8 {
    if (buf.len == 0) return error.NameTooLong;
    const root = try rootNode();
    var cur = retained(base orelse root);
    defer cur.release();
    var pos = buf.len;
    while (cur != root) {
        var entry: vnode_mod.DirEntry = undefined;
        const next = try ascend(cur, &entry);
        cur.release();
        cur = next;
        const name = entry.name();
        if (pos < name.len + 1) return error.NameTooLong;
        pos -= name.len + 1;
        buf[pos] = '/';
        @memcpy(buf[pos + 1 ..][0..name.len], name);
    }
    if (pos == buf.len) {
        pos -= 1;
        buf[pos] = '/';
    }
    return buf[pos..];
}

/// Retry a parent walk that raced a directory move. An overlong displayed
/// name does not affect relative I/O through the same directory reference.
pub fn pathOf(base: ?*Vnode, buf: []u8) VfsError![]const u8 {
    while (true) {
        const generation = vnode_mod.move_generation.load(.acquire);
        const result = buildPath(base, buf);
        if (generation == vnode_mod.move_generation.load(.acquire)) return result;
    }
}

test "mutation paths preserve prefixes, reject final dots and guard root" {
    const t = std.testing;
    const nested = try splitLeaf("/a//b/../long name///");
    try t.expectEqualStrings("/a//b/../", nested.prefix);
    try t.expectEqualStrings("long name", nested.leaf);
    try t.expectEqualStrings(".", (try splitLeaf("relative")).prefix);
    try t.expectError(error.NotFound, splitLeaf(""));
    try t.expectError(error.Busy, splitLeaf("///"));
    try t.expectError(error.InvalidPath, splitLeaf("dir/../"));
    try t.expectError(error.InvalidPath, splitLeaf("./"));
    try t.expectError(error.NameTooLong, splitLeaf(&@as([129]u8, @splat('x'))));
}

test "component walks cross retained mount parents and never erase missing prefixes" {
    const t = std.testing;
    const Stub = struct {
        const ops = vnode_mod.VnodeOps{
            .stat = stat,
            .destroy = destroy,
            .lookup = lookup,
        };
        fn lookup(_: *Vnode, _: []const u8) VfsError!*Vnode {
            return error.NotFound;
        }
        fn stat(_: *Vnode) vnode_mod.NodeStat {
            unreachable;
        }
        fn destroy(_: *Vnode) void {
            unreachable;
        }
    };
    var root = Vnode.init(.directory, 0o755, &Stub.ops);
    var tmp = Vnode.init(.directory, 0o755, &Stub.ops);
    var nested = Vnode.init(.directory, 0o755, &Stub.ops);
    var file = Vnode.init(.file, 0o644, &Stub.ops);
    try t.expectEqual(0, mount_count);
    defer {
        for (mounts[0..mount_count]) |*m| {
            m.root.?.release();
            if (m.parent) |dir| dir.release();
            m.* = .{};
        }
        mount_count = 0;
    }
    try mount("/", &root);
    try mount("/tmp", &tmp);
    try mount("/tmp/sub", &nested);
    var overlay = vnode_mod.DirEntry.init(0, .directory, "tmp");
    visibleEntry(&root, &overlay);
    try t.expectEqual(tmp.ino, overlay.ino);
    overlay = vnode_mod.DirEntry.init(7, .file, "untouched");
    visibleEntry(&root, &overlay);
    try t.expectEqual(7, overlay.ino);
    const child_dir = try resolve(&tmp, ".//sub/../../tmp/./sub/");
    defer child_dir.release();
    try t.expectEqual(&nested, child_dir);
    const clamped = try resolve(child_dir, "../../../..");
    defer clamped.release();
    try t.expectEqual(&root, clamped);
    const absolute = try resolve(&file, "/tmp");
    defer absolute.release();
    try t.expectEqual(&tmp, absolute);
    try t.expectError(error.NotADirectory, resolve(&file, ".."));
    try t.expectError(error.NotFound, resolve(&tmp, "missing/../sub"));
    try t.expectError(error.Busy, mutationParent(&nested, "../sub"));
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("/", try pathOf(null, &buf));
    try t.expectEqualStrings("/tmp/sub", try pathOf(child_dir, &buf));
    try t.expectError(error.NameTooLong, pathOf(child_dir, buf[0..7]));
    try t.expectEqual(3, nested.ref_count.load(.acquire));
    try t.expectEqual(4, tmp.ref_count.load(.acquire));
    try t.expectEqual(4, root.ref_count.load(.acquire));
}

test "direct links respect no-follow, trailing slash, loop bounds and reference ownership" {
    const t = std.testing;
    const Link = struct {
        vnode: Vnode,
        target: *Vnode,
        const ops = vnode_mod.VnodeOps{
            .stat = stat,
            .destroy = destroy,
            .follow = follow,
            .lookup = lookup,
        };
        fn lookup(node: *Vnode, name: []const u8) VfsError!*Vnode {
            const self: *@This() = @fieldParentPtr("vnode", node);
            if (!mem.eql(u8, name, "link")) return error.NotFound;
            return retained(self.target);
        }
        fn follow(node: *Vnode) VfsError!*Vnode {
            const self: *@This() = @fieldParentPtr("vnode", node);
            return retained(self.target);
        }
        fn stat(_: *Vnode) vnode_mod.NodeStat {
            unreachable;
        }
        fn destroy(_: *Vnode) void {
            unreachable;
        }
    };
    var file = Vnode.init(.file, 0o400, &Link.ops);
    var link = Link{ .vnode = Vnode.init(.symlink, 0o777, &Link.ops), .target = &file };
    var dir = Link{ .vnode = Vnode.init(.directory, 0o555, &Link.ops), .target = &link.vnode };
    const itself = try resolveFinal(&dir.vnode, "link", false);
    try t.expectEqual(&link.vnode, itself);
    itself.release();
    const target = try resolve(&dir.vnode, "link");
    try t.expectEqual(&file, target);
    target.release();
    try t.expectError(error.NotADirectory, resolveFinal(&dir.vnode, "link/", false));
    link.target = &dir.vnode;
    const nested = try resolveFinal(&dir.vnode, "link/link", false);
    try t.expectEqual(&link.vnode, nested);
    nested.release();
    link.target = &link.vnode;
    try t.expectError(error.LinkLoop, resolve(&dir.vnode, "link"));
    try t.expectEqual(1, link.vnode.ref_count.load(.acquire));
    try t.expectEqual(1, dir.vnode.ref_count.load(.acquire));
    try t.expectEqual(1, file.ref_count.load(.acquire));
}
