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

/// Normalizes `raw_path` relative to `cwd` into a canonical absolute path inside `out_buf`.
pub fn normalizePath(cwd: []const u8, raw_path: []const u8, out_buf: []u8) VfsError![]const u8 {
    if (raw_path.len == 0) return error.InvalidPath;

    var parts: [32][]const u8 = undefined;
    var depth: usize = 0;

    if (raw_path[0] != '/') {
        var cwd_it = mem.splitScalar(u8, cwd, '/');
        while (cwd_it.next()) |comp| {
            if (comp.len == 0 or mem.eql(u8, comp, ".")) continue;
            if (mem.eql(u8, comp, "..")) {
                if (depth > 0) depth -= 1;
            } else {
                if (depth >= parts.len) return error.NameTooLong;
                parts[depth] = comp;
                depth += 1;
            }
        }
    }

    var it = mem.splitScalar(u8, raw_path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or mem.eql(u8, comp, ".")) continue;
        if (mem.eql(u8, comp, "..")) {
            if (depth > 0) depth -= 1;
        } else {
            if (depth >= parts.len) return error.NameTooLong;
            parts[depth] = comp;
            depth += 1;
        }
    }

    if (depth == 0) {
        if (out_buf.len < 1) return error.NameTooLong;
        out_buf[0] = '/';
        return out_buf[0..1];
    }

    var pos: usize = 0;
    for (parts[0..depth]) |comp| {
        if (pos + 1 + comp.len > out_buf.len) return error.NameTooLong;
        out_buf[pos] = '/';
        pos += 1;
        @memcpy(out_buf[pos .. pos + comp.len], comp);
        pos += comp.len;
    }
    return out_buf[0..pos];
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

fn ascend(node: *Vnode, entry: ?*vnode_mod.DirEntry) VfsError!*Vnode {
    for (mounts[0..mount_count]) |*m| {
        if (node != m.root) continue;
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
    if (leaf.len > 128) return error.NameTooLong;
    if (mem.eql(u8, leaf, ".")) return retained(parent);
    if (mem.eql(u8, leaf, "..")) return ascend(parent, null);
    if (mountedChild(parent, leaf)) |node| return retained(node);
    const lookup = parent.ops.lookup orelse return error.NotSupported;
    return lookup(parent, leaf);
}

/// Null denotes the namespace root. Absolute inputs ignore the supplied base.
pub fn resolve(base: ?*Vnode, path: []const u8) VfsError!*Vnode {
    if (path.len == 0) return error.NotFound;
    var cur = retained(if (path[0] == '/') try rootNode() else base orelse try rootNode());
    errdefer cur.release();
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |leaf| {
        const next = try child(cur, leaf);
        cur.release();
        cur = next;
    }
    if (path[path.len - 1] == '/' and cur.kind != .directory) return error.NotADirectory;
    return cur;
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
    if (pos == buf.len) return "/";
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

test "normalizePath handles absolute, relative, dot, dotdot, and root clamping" {
    const testing = std.testing;
    var buf: [256]u8 = undefined;

    try testing.expectEqualStrings("/", try normalizePath("/", "/", &buf));
    try testing.expectEqualStrings("/", try normalizePath("/", "/../../../", &buf));
    try testing.expectEqualStrings("/etc/motd", try normalizePath("/", "etc//./motd", &buf));
    try testing.expectEqualStrings("/tmp/a", try normalizePath("/tmp/sub", "../a", &buf));
    try testing.expectEqualStrings("/bin/sh", try normalizePath("/tmp", "/bin/./ls/../sh", &buf));
}
