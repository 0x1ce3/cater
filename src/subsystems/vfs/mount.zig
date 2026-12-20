//! VFS mount table and canonical POSIX path normalization.
//!
//! Resolves absolute and relative paths against the longest matching mount
//! prefix (`/` -> `tarfs`, `/tmp` -> `ramfs`, `/dev` -> `devfs`), collapsing
//! `.`, `..`, and redundant `/` separators cleanly without escaping root `/`.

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

    // Replace existing mount at exact path if already present.
    for (mounts[0..mount_count]) |*m| {
        if (mem.eql(u8, m.prefix(), mount_path)) {
            if (m.root) |old| old.release();
            root.retain();
            m.root = root;
            return;
        }
    }

    if (mount_count >= max_mounts) return error.OutOfMemory;
    root.retain();
    var entry = MountEntry{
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

/// Resolves canonical absolute path `canon_path` to a retained `*Vnode`.
pub fn lookupCanonical(canon_path: []const u8) VfsError!*Vnode {
    const match = findBestMount(canon_path) orelse return error.NotFound;
    var cur = match.root;
    cur.retain();
    errdefer cur.release();

    if (match.rel_path.len == 0) return cur;

    var it = mem.splitScalar(u8, match.rel_path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        if (cur.kind != .directory) return error.NotADirectory;
        const lookup_fn = cur.ops.lookup orelse return error.NotSupported;
        const next = try lookup_fn(cur, comp);
        cur.release();
        cur = next;
    }
    return cur;
}

/// Resolves the parent directory of `canon_path` and returns `(retained parent, leaf_name)`.
pub fn lookupParentCanonical(canon_path: []const u8) VfsError!ParentLookup {
    if (canon_path.len <= 1 or canon_path[0] != '/') return error.InvalidPath;
    const last_slash = mem.lastIndexOfScalar(u8, canon_path, '/') orelse return error.InvalidPath;
    const parent_path = if (last_slash == 0) "/" else canon_path[0..last_slash];
    const leaf = canon_path[last_slash + 1 ..];
    if (leaf.len == 0) return error.InvalidPath;

    const parent = try lookupCanonical(parent_path);
    errdefer parent.release();
    if (parent.kind != .directory) return error.NotADirectory;

    return .{
        .parent = parent,
        .leaf_name = leaf,
    };
}

/// A rename may not move a mount root or cross filesystem boundaries.
pub fn checkMove(old: []const u8, new: []const u8) VfsError!void {
    const a = findBestMount(old) orelse return error.NotFound;
    const b = findBestMount(new) orelse return error.NotFound;
    if (a.rel_path.len == 0 or b.rel_path.len == 0) return error.Busy;
    if (a.root != b.root) return error.CrossDevice;
}

const MountMatch = struct {
    root: *Vnode,
    rel_path: []const u8,
};

fn findBestMount(canon_path: []const u8) ?MountMatch {
    var best_idx: ?usize = null;
    var best_len: usize = 0;

    for (mounts[0..mount_count], 0..) |*m, idx| {
        if (m.root == null) continue;
        const pfx = m.prefix();
        const matches = if (mem.eql(u8, pfx, "/"))
            canon_path.len >= 1 and canon_path[0] == '/'
        else
            mem.startsWith(u8, canon_path, pfx) and
                (canon_path.len == pfx.len or canon_path[pfx.len] == '/');

        if (matches and pfx.len >= best_len) {
            best_len = pfx.len;
            best_idx = idx;
        }
    }

    const idx = best_idx orelse return null;
    const pfx = mounts[idx].prefix();
    const root = mounts[idx].root.?;
    const rel = if (mem.eql(u8, pfx, "/"))
        canon_path[1..]
    else if (canon_path.len == pfx.len)
        ""
    else
        canon_path[pfx.len + 1 ..];

    return .{
        .root = root,
        .rel_path = rel,
    };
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
