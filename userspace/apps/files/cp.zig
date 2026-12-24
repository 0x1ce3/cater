//! Userspace file and tree copying. Each regular file is staged next to its
//! destination, synchronized and closed before a single rename publishes it.
//! Directory handles keep traversal independent of the process working directory.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.posix;
const dir = cater.directory;

fn metadata(fd: i32) !abi.Stat {
    var st: abi.Stat = undefined;
    if (api.fstat(fd, &st) < 0) return error.StatFailed;
    return st;
}

fn lookup(parent: i32, name: [:0]const u8) !?abi.Stat {
    var st: abi.Stat = undefined;
    const rc = api.fstatat(parent, name.ptr, &st, abi.AT_SYMLINK_NOFOLLOW);
    if (rc == abi.negErrno(.ENOENT)) return null;
    if (rc < 0) return error.StatFailed;
    return st;
}

fn source(parent: i32, name: [:0]const u8) !i32 {
    const rc = api.openat(parent, name.ptr, abi.O_RDONLY, 0);
    if (rc < 0) return error.SourceOpenFailed;
    return @intCast(rc);
}

// Comparing retained directory identities also covers "..", mounted roots
// and case-insensitive aliases. A textual prefix comparison cannot do this.
fn checkParent(parent: i32, forbidden: u64) !void {
    var current = try dir.open(parent, ".");
    defer _ = api.close(current);
    var ino = (try metadata(current)).st_ino;
    while (true) {
        if (ino == forbidden) return error.CopyIntoSelf;
        const up = try dir.open(current, "..");
        _ = api.close(current);
        current = up;
        const next = (try metadata(current)).st_ino;
        if (next == ino) return;
        ino = next;
    }
}

fn ensureDirectory(parent: i32, name: [:0]const u8, forbidden: u64) !i32 {
    if (try lookup(parent, name)) |st| {
        if (st.st_ino == forbidden) return error.CopyIntoSelf;
        if (st.st_mode & abi.S_IFMT != abi.S_IFDIR) return error.NotDirectory;
    } else if (api.mkdirat(parent, name.ptr, 0o755) < 0) return error.MkdirFailed;
    const fd = api.openat(parent, name.ptr, abi.O_RDONLY | abi.O_DIRECTORY | abi.O_NOFOLLOW, 0);
    if (fd < 0) return error.DirectoryOpenFailed;
    return @intCast(fd);
}

fn transfer(input: i32, output: i32, stamps: Copy.DirectoryState) !void {
    // Preserve the staging and fsync contract across short in-kernel copies.
    // Generated procfs records can report a zero size while still readable.
    while (true) {
        const n = api.copyFileRange(input, null, output, null, 1024 * 1024, 0);
        if (n == abi.negErrno(.EINTR)) continue;
        if (n == 0 or n == abi.negErrno(.EXDEV) or n == abi.negErrno(.EOPNOTSUPP)) break;
        if (n < 0) return error.CopyFailed;
    }
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = api.read(input, &buf);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try cater.io.writeFully(output, buf[0..@intCast(n)]);
    }
    if (stamps) |pair| {
        if (api.futimens(output, &pair) < 0) return error.SetTimesFailed;
    }
    if (api.fsync(output) < 0) return error.SyncFailed;
}

const Copy = struct {
    exclusive: bool = false,
    recursive: bool = false,
    preserve: bool = false,
    physical: bool = false,
    output_ino: u64 = 0,

    /// A pre-read snapshot keeps directory access times stable across traversal.
    pub const DirectoryState = ?[2]abi.Timespec;

    /// Capture the source directory before the first getdents call.
    pub fn enter(self: Copy, fd: i32) !DirectoryState {
        if (!self.preserve) return null;
        return cater.datetime.fileTimes(try metadata(fd));
    }

    /// Restore directory times only after the final child has been installed.
    pub fn leave(_: Copy, output: ?i32, state: DirectoryState) !void {
        if (state) |pair| {
            if (api.futimens(output.?, &pair) < 0) return error.SetTimesFailed;
        }
    }

    fn regular(self: Copy, input: i32, parent: i32, name: [:0]const u8) !void {
        const st = try metadata(input);
        if (st.st_mode & abi.S_IFMT != abi.S_IFREG) return error.NotRegular;
        if (try lookup(parent, name)) |target| {
            if (target.st_ino == st.st_ino) return error.SameFile;
            if (target.st_mode & abi.S_IFMT != abi.S_IFREG) return error.NotRegular;
            if (self.exclusive) return error.AlreadyExists;
        }
        for (0..64) |i| {
            var buf: [48]u8 = undefined;
            const temp = std.fmt.bufPrint(&buf, ".cp-{d}-{d}\x00", .{ api.getpid(), i }) catch unreachable;
            const tmp = temp[0 .. temp.len - 1 :0];
            if (std.ascii.eqlIgnoreCase(tmp, name)) continue;
            const raw = api.openat(parent, tmp.ptr, abi.O_CREAT | abi.O_EXCL | abi.O_WRONLY, 0o644);
            if (raw == abi.negErrno(.EEXIST)) continue;
            if (raw < 0) return error.CreateFailed;
            const fd: i32 = @intCast(raw);
            errdefer _ = api.unlinkat(parent, tmp.ptr, 0);
            const result = transfer(input, fd, if (self.preserve) cater.datetime.fileTimes(st) else null);
            const closed = api.close(fd);
            try result;
            if (closed < 0) return error.CloseFailed;
            const flags: u32 = if (self.exclusive) abi.RENAME_NOREPLACE else 0;
            const rc = api.renameat2(parent, tmp.ptr, parent, name.ptr, flags);
            if (rc == abi.negErrno(.EEXIST)) return error.AlreadyExists;
            if (rc == abi.negErrno(.EBUSY)) return error.TargetBusy;
            if (rc < 0) return error.RenameFailed;
            return;
        }
        return error.TemporaryNamesBusy;
    }

    fn symbolic(self: Copy, parent: i32, old: [:0]const u8, out: i32, name: [:0]const u8) !void {
        var text: [4096]u8 = undefined;
        const n = api.readlinkat(parent, old.ptr, text[0 .. text.len - 1]);
        if (n < 0) return error.ReadlinkFailed;
        const len: usize = @intCast(n);
        text[len] = 0;
        var src: abi.Stat = undefined;
        var dst: abi.Stat = undefined;
        if (api.fstatat(parent, old.ptr, &src, abi.AT_SYMLINK_NOFOLLOW) < 0) return error.StatFailed;
        if (api.fstatat(out, name.ptr, &dst, abi.AT_SYMLINK_NOFOLLOW) == 0 and dst.st_ino == src.st_ino)
            return error.SameFile;
        const rc = cater.links.install(.{ .symbolic = text[0..len :0] }, out, name, !self.exclusive);
        if (rc == abi.negErrno(.EEXIST)) return error.AlreadyExists;
        if (rc < 0) return error.SymlinkFailed;
    }

    /// Copy a child using its two parent handles. Never descend through
    /// a symbolic link encountered inside a directory tree.
    pub fn file(self: Copy, parent: i32, output: ?i32, entry: abi.Dirent, path: []const u8) !void {
        errdefer cater.io.eprint("cp: failed at {s}\n", .{path});
        if (entry.kind == abi.DT_LNK) return self.symbolic(parent, entry.name, output.?, entry.name);
        if (entry.kind != abi.DT_REG) return error.NotRegular;
        const input = try source(parent, entry.name);
        defer _ = api.close(input);
        try self.regular(input, output.?, entry.name);
    }

    /// Pair an input directory with its output and guard against a concurrent move.
    pub fn directory(self: Copy, child: i32, output: ?i32, entry: abi.Dirent, path: []const u8) !?i32 {
        errdefer cater.io.eprint("cp: failed at {s}\n", .{path});
        const ino = (try metadata(child)).st_ino;
        if (ino == self.output_ino) return error.CopyIntoSelf;
        return try ensureDirectory(output.?, entry.name, ino);
    }

    fn run(self: *Copy, src: [:0]const u8, dst: [:0]const u8) !void {
        if (src.len == 0 or dst.len == 0) return error.EmptyPath;
        var st: abi.Stat = undefined;
        const link = (self.physical or self.recursive) and
            api.fstatat(abi.AT_FDCWD, src.ptr, &st, abi.AT_SYMLINK_NOFOLLOW) == 0 and st.st_mode & abi.S_IFMT == abi.S_IFLNK;
        const input = if (link) -1 else try source(abi.AT_FDCWD, src);
        defer if (!link) {
            _ = api.close(input);
        };
        if (!link) st = try metadata(input);
        const tree = st.st_mode & abi.S_IFMT == abi.S_IFDIR;
        if (tree and !self.recursive) return error.RecursiveFlagRequired;
        const info = try lookup(abi.AT_FDCWD, dst);
        const into = info != null and info.?.st_mode & abi.S_IFMT == abi.S_IFDIR;
        if (!into and !tree and dst[dst.len - 1] == '/') return error.NotDirectory;
        const target = std.mem.trimEnd(u8, dst, "/");
        const prefix = if (std.mem.lastIndexOfScalar(u8, target, '/')) |i| target[0 .. i + 1] else ".";
        const leaf = dir.basename(if (into) src else dst);
        if (leaf.len == 0 or std.mem.eql(u8, leaf, "..")) return error.InvalidName;
        var parent_buf: [256]u8 = undefined;
        var name_buf: [256]u8 = undefined;
        const parent = try dir.open(abi.AT_FDCWD, try terminated(&parent_buf, if (into) dst else prefix));
        defer _ = api.close(parent);
        const name = (try terminated(&name_buf, leaf))[0..leaf.len :0];
        if (link) return self.symbolic(abi.AT_FDCWD, src, parent, name);
        if (!tree) return self.regular(input, parent, name);
        try checkParent(parent, st.st_ino);
        const output = try ensureDirectory(parent, name, st.st_ino);
        defer _ = api.close(output);
        self.output_ino = (try metadata(output)).st_ino;
        try dir.walk(input, src, output, self.*);
    }
};

fn terminated(buf: []u8, value: []const u8) ![*:0]const u8 {
    if (value.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..value.len], value);
    buf[value.len] = 0;
    return buf[0..value.len :0].ptr;
}

/// Copy one file or directory. -n rejects an existing target file.
pub fn main(args: []const [:0]const u8) u8 {
    var copy: Copy = .{};
    var rest = args[1..];
    while (rest.len > 0 and std.mem.startsWith(u8, rest[0], "-")) {
        const flag = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        if (std.mem.eql(u8, flag, "--preserve=timestamps")) {
            copy.preserve = true;
            continue;
        }
        if (flag.len == 1) return usage();
        for (flag[1..]) |c| switch (c) {
            'r', 'R' => copy.recursive = true,
            'n' => copy.exclusive = true,
            'P' => copy.physical = true,
            'p' => copy.preserve = true,
            else => return usage(),
        };
    }
    if (rest.len != 2) return usage();
    copy.run(rest[0], rest[1]) catch |err| {
        cater.io.eprint("cp: {s} -> {s}: {s}\n", .{ rest[0], rest[1], @errorName(err) });
        return 1;
    };
    return 0;
}

fn usage() u8 {
    cater.io.eprint("usage: cp [-rnpP] [--preserve=timestamps] source destination\n", .{});
    return 2;
}
