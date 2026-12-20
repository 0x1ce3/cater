//! Userspace preorder traversal using borrowed names and directory handles.
//! Filters affect output only, so a nonmatching directory is still searched.

const std = @import("std");
const cater = @import("cater");
const abi = cater.abi.posix;
const dir = cater.directory;

const Search = struct {
    filter: ?[]const u8,

    fn emit(self: Search, name: []const u8, path: []const u8) !void {
        if (self.filter) |value| if (!std.mem.eql(u8, name, value)) return;
        try cater.io.writeFully(1, path);
        try cater.io.writeFully(1, "\n");
    }

    /// Print a matching leaf of any type without opening a device.
    pub fn file(self: Search, _: i32, _: ?i32, entry: abi.Dirent, path: []const u8) !void {
        try self.emit(entry.name, path);
    }

    /// Report a directory before visiting its children.
    pub fn directory(self: Search, _: i32, _: ?i32, entry: abi.Dirent, path: []const u8) !?i32 {
        try self.emit(entry.name, path);
        return null;
    }
};

fn search(root: [:0]const u8, query: Search) !void {
    var st: abi.Stat = undefined;
    if (cater.posix.stat(root.ptr, &st) < 0) return error.StatFailed;
    try query.emit(dir.basename(root), root);
    if (st.st_mode & abi.S_IFMT != abi.S_IFDIR) return;
    const fd = try dir.open(abi.AT_FDCWD, root.ptr);
    defer _ = cater.posix.close(fd);
    try dir.walk(fd, root, null, query);
}

/// List a path and its descendants, optionally matching an exact basename.
pub fn main(args: []const [:0]const u8) u8 {
    var root: [:0]const u8 = ".";
    var rest = args[1..];
    if (rest.len > 0 and !std.mem.startsWith(u8, rest[0], "-")) {
        root = rest[0];
        rest = rest[1..];
    }
    if (rest.len != 0 and (rest.len != 2 or !std.mem.eql(u8, rest[0], "-name"))) {
        cater.io.eprint("usage: find [path] [-name basename]\n", .{});
        return 2;
    }
    search(root, .{ .filter = if (rest.len > 0) rest[1] else null }) catch |err| {
        cater.io.eprint("find: {s}: {s}\n", .{ root, @errorName(err) });
        return 1;
    };
    return 0;
}
