//! U-mode storage integration checks. PID 1 runs these serially and owns child cleanup.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const posix = cater.abi.posix;
const native = cater.abi.native;
const support = @import("support.zig");
const passed = support.passed;
const assert = support.assert;
const tool = @import("command.zig").tool;

// The runner requires different markers on two fresh boots of the same disk.
// Reopening the file in the original kernel would also exercise its caches.
/// Exercise storage.
pub fn checkStorage() bool {
    const path = "/data/check.bin";
    const api = cater.posix;
    var expected: [1031]u8 = @splat(0);
    for (expected[0..700], 0..) |*ch, i| ch.* = @truncate(i * 17);
    @memcpy(expected[1025..], "Cater!");

    const existing = api.open(path, posix.O_RDONLY, 0);
    const first = existing == posix.negErrno(.ENOENT);
    if (first) {
        const fd: i32 = @intCast(api.open(path, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(fd >= 0, "suite8: create failed");
        assert(api.write(fd, expected[0..700]) == 700, "suite8: spanning write failed");
        assert(api.lseek(fd, 1025, posix.SEEK_SET) == 1025, "suite8: seek failed");
        assert(api.write(fd, "Cater") == 5, "suite8: extending write failed");
        assert(api.close(fd) == 0, "suite8: close failed");
        const append_fd: i32 = @intCast(api.open("/data/CHECK.BIN", posix.O_WRONLY | posix.O_APPEND, 0));
        assert(append_fd >= 0 and api.write(append_fd, "!") == 1, "suite8: append failed");
        assert(api.close(append_fd) == 0, "suite8: close after append failed");

        const tmp = "/data/temp.bin";
        const tmp_fd: i32 = @intCast(api.open(tmp, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(tmp_fd >= 0 and api.write(tmp_fd, &expected) == expected.len, "suite8: second file failed");
        assert(api.unlink(tmp, 0) == posix.negErrno(.EBUSY), "suite8: unlinked an open file");
        _ = api.close(tmp_fd);
        const empty: i32 = @intCast(api.open(tmp, posix.O_RDWR | posix.O_TRUNC, 0));
        assert(empty >= 0 and api.lseek(empty, 0, posix.SEEK_END) == 0, "suite8: truncation failed");
        assert(api.lseek(empty, 100_000_000, posix.SEEK_SET) == 100_000_000, "suite8: large seek failed");
        assert(api.write(empty, "x") == posix.negErrno(.ENOSPC), "suite8: expected ENOSPC");
        _ = api.close(empty);
        assert(api.unlink(tmp, 0) == 0, "suite8: unlink failed");
    }
    assert(api.open("/data/temp.bin", posix.O_RDONLY, 0) == posix.negErrno(.ENOENT), "suite8: deleted entry still visible");
    const fd: i32 = @intCast(if (first) api.open(path, posix.O_RDONLY, 0) else existing);
    assert(fd >= 0, "suite8: reopen failed");
    var st: posix.Stat = .{};
    assert(api.fstat(fd, &st) == 0 and st.st_size == expected.len, "suite8: size mismatch");
    var buf: [expected.len]u8 = undefined;
    assert(api.read(fd, &buf) == buf.len and mem.eql(u8, &buf, &expected), "suite8: content mismatch");
    assert(api.read(fd, &buf) == 0 and api.close(fd) == 0, "suite8: EOF or close failed");

    const dir: i32 = @intCast(api.open("/data", posix.O_RDONLY | posix.O_DIRECTORY, 0));
    const n = api.getdents64(dir, &buf);
    assert(n > 0 and mem.indexOf(u8, buf[0..@intCast(n)], "check.bin") != null, "suite8: directory entry missing");
    _ = api.close(dir);
    checkPersistentDirectories(first);

    if (first) {
        cater.io.writeAll(1, passed(8) ++ "FAT32 saved\n");
    } else {
        cater.io.writeAll(1, passed(8) ++ "FAT32 restored\n");
    }
    return first;
}

fn checkPersistentDirectories(first: bool) void {
    const api = cater.posix;
    const parent = "/data/Project Notes";
    const folder = parent ++ "/archive";
    const name = "Volume test report.txt";
    const payload = "saved in a subdirectory";
    if (first) {
        assert(api.mkdir(parent, 0o755) == 0, "suite8: mkdir parent failed");
        assert(api.mkdir(folder, 0o755) == 0, "suite8: mkdir child failed");
        const fd: i32 = @intCast(api.open(folder ++ "/" ++ name, posix.O_CREAT | posix.O_WRONLY, 0o644));
        assert(fd >= 0 and api.write(fd, payload) == payload.len, "suite8: nested write failed");
        assert(api.close(fd) == 0, "suite8: nested close failed");
    }
    assert(api.mkdir("/data/project notes", 0o755) == posix.negErrno(.EEXIST), "suite8: duplicate directory");
    assert(api.unlink(folder, 0) == posix.negErrno(.EISDIR), "suite8: unlink directory");
    assert(api.unlink(folder, posix.AT_REMOVEDIR) == posix.negErrno(.ENOTEMPTY), "suite8: removed nonempty directory");
    assert(api.chdir("/data/project NOTES/ARCHIVE") == 0, "suite8: nested chdir failed");
    var buf: [512]u8 = undefined;
    const dir: i32 = @intCast(api.open(".", posix.O_RDONLY | posix.O_DIRECTORY, 0));
    assert(api.getdents64(dir, buf[0..32]) == posix.negErrno(.EINVAL), "suite8: short listing buffer looked like EOF");
    const n = api.getdents64(dir, &buf);
    assert(n > 0 and mem.indexOf(u8, buf[0..@intCast(n)], name) != null, "suite8: long name missing");
    const fd: i32 = @intCast(api.open("../archive/volume test report.TXT", posix.O_RDONLY, 0));
    assert(fd >= 0 and api.read(fd, &buf) == payload.len, "suite8: nested read failed");
    assert(mem.eql(u8, buf[0..payload.len], payload), "suite8: nested payload mismatch");
    assert(api.unlink("volume~1.txt", 0) == posix.negErrno(.EBUSY), "suite8: alias bypassed open file");
    assert(api.close(fd) == 0, "suite8: close report failed");
    if (!first) {
        assert(api.unlink(name, 0) == 0, "suite8: remove report failed");
        assert(api.unlink("./", posix.AT_REMOVEDIR) == posix.negErrno(.EINVAL), "suite8: dot removal allowed");
        assert(api.unlink("..", posix.AT_REMOVEDIR) == posix.negErrno(.EINVAL), "suite8: dot-dot removal allowed");
        assert(api.unlink(folder, posix.AT_REMOVEDIR) == posix.negErrno(.EBUSY), "suite8: removed open directory");
    }
    assert(api.close(dir) == 0 and api.chdir("/") == 0, "suite8: leave directory failed");
    if (!first) {
        assert(api.unlink(folder, posix.AT_REMOVEDIR) == 0, "suite8: remove archive failed");
        assert(api.unlink(parent, posix.AT_REMOVEDIR) == 0, "suite8: remove parent failed");
        assert(api.chdir(parent) == posix.negErrno(.ENOENT), "suite8: removed directory visible");
    }
}

const archive = "/data/Release folder";
const moved_path = archive ++ "/Release notes.txt";
const mapped_path = archive ++ "/Mapped file.bin";

/// Exercise moves.
pub fn checkMoves() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const cwd = posix.AT_FDCWD;
    const src = "/data/source.tmp";
    var st: posix.Stat = .{};
    const first = api.stat(archive, &st) == neg(.ENOENT);
    if (first) {
        assert(api.mkdir("/data/staging", 0o755) == 0, "suite30: staging");
        assert(api.mkdir("/data/staging/sub", 0o755) == 0, "suite30: nested directory");
        assert(api.rename("/data/staging", "/data/staging/sub/invalid") == neg(.EINVAL), "suite30: cycle");
        assert(api.rename("/data/staging/sub", archive) == 0, "suite30: move directory");
        assert(api.unlink("/data/staging", posix.AT_REMOVEDIR) == 0, "suite30: old parent");
        const fd: i32 = @intCast(api.open(src, posix.O_CREAT | posix.O_RDWR, 0o644));
        const target: i32 = @intCast(api.open(moved_path, posix.O_CREAT | posix.O_RDWR, 0o644));
        assert(fd >= 0 and target >= 0 and api.write(fd, "moved") == 5 and api.write(target, "old") == 3, "suite30: files");
        assert(api.renameat2(cwd, src, cwd, moved_path, posix.RENAME_NOREPLACE) == neg(.EEXIST), "suite30: no replace");
        assert(api.rename(src, moved_path) == neg(.EBUSY) and api.close(target) == 0, "suite30: busy target");
        assert(api.rename(src, "/tmp/bad") == neg(.EXDEV), "suite30: cross mount");
        assert(api.renameat2(cwd, src, cwd, moved_path, 2) == neg(.EINVAL), "suite30: flags");
        assert(api.renameat2(63, "source.tmp", cwd, moved_path, 0) == neg(.EBADF), "suite30: directory base");
        assert(api.rename("/data", archive) == neg(.EBUSY), "suite30: mount root");
        assert(api.rename(src, "/data/.") == neg(.EINVAL), "suite30: dot");
        assert(api.rename(src, moved_path) == 0, "suite30: replace");
        assert(api.stat(src, &st) == neg(.ENOENT) and api.stat(moved_path, &st) == 0, "suite30: publication");
        const ino = st.st_ino;
        assert(api.fstat(fd, &st) == 0 and st.st_ino == ino, "suite30: source identity");
        var link: [32]u8 = undefined;
        const fd_name = std.fmt.bufPrintSentinel(&link, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
        var name: [128]u8 = undefined;
        assert(api.readlinkat(cwd, fd_name.ptr, &name) == moved_path.len and mem.eql(u8, name[0..moved_path.len], moved_path), "suite30: moved descriptor link");
        assert(api.write(fd, "!") == 1 and api.fdatasync(fd) == 0 and api.close(fd) == 0, "suite30: live write");
        const dir: i32 = @intCast(api.open(archive, posix.O_RDONLY | posix.O_DIRECTORY, 0));
        assert(dir >= 0 and api.fsync(dir) == 0 and api.close(dir) == 0, "suite30: directory sync");
    }
    var buf: [16]u8 = undefined;
    const fd: i32 = @intCast(api.open(moved_path, posix.O_RDONLY, 0));
    assert(fd >= 0 and api.read(fd, &buf) == 6 and mem.eql(u8, buf[0..6], "moved!"), "suite30: verify contents");
    assert(api.close(fd) == 0 and api.fsync(fd) == neg(.EBADF) and api.fsync(1) == neg(.EINVAL), "suite30: sync errors");
    assert(api.stat(src, &st) == neg(.ENOENT), "suite30: old name");
    cater.io.writeAll(1, if (first) passed(30) ++ "FAT32 moves saved\n" else passed(30) ++ "FAT32 moves restored\n");
}

/// Exercise mappings.
pub fn checkMappings() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const page = 4096;
    const length = 2 * page + 5;
    const rw = posix.PROT_READ | posix.PROT_WRITE;
    const original = "/data/map.tmp";
    const existing = api.open(mapped_path, posix.O_RDONLY, 0);
    const first = existing == neg(.ENOENT);
    if (first) {
        const fd: i32 = @intCast(api.open(original, posix.O_RDWR | posix.O_CREAT, 0o644));
        assert(fd >= 0 and api.lseek(fd, length - 1, posix.SEEK_SET) == length - 1 and api.write(fd, "!") == 1, "suite31: grow file");
        const wo: i32 = @intCast(api.open(original, posix.O_WRONLY, 0));
        assert(api.mmap(0, page, rw, posix.MAP_PRIVATE, wo, 0) == neg(.EACCES) and cater.native.fileAsVmo(wo) == neg(.EACCES), "suite31: write-only descriptor");
        assert(api.close(wo) == 0, "suite31: close writer");
        const ro: i32 = @intCast(api.open(original, posix.O_RDONLY, 0));
        assert(api.mmap(0, page, rw, posix.MAP_SHARED, ro, 0) == neg(.EACCES), "suite31: access");
        assert(api.mmap(0, page, rw, posix.MAP_PRIVATE, fd, 1) == neg(.EINVAL), "suite31: unaligned offset");
        assert(api.mmap(0, page, rw, posix.MAP_SHARED, fd, 1 << 32) == neg(.EINVAL), "suite31: offset overflow");
        const rc = api.mmap(0, length, rw, posix.MAP_SHARED, fd, 0);
        assert(rc > 0, "suite31: shared");
        const base: u64 = @intCast(rc);
        const view: [*]volatile u8 = @ptrFromInt(base);
        const second = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, ro, page);
        assert(second > 0, "suite31: second mapping");
        const alias: [*]const volatile u8 = @ptrFromInt(@as(u64, @intCast(second)));
        view[0] = 'A';
        view[page] = 'B';
        view[length] = 'X';
        assert(alias[0] == 'B' and view[length - 1] == '!', "suite31: page alias");
        assert(api.rename(original, mapped_path) == 0, "suite31: rename mapped");
        assert(api.write(fd, "x") == 1 and view[length] == 'x', "suite31: grow through descriptor");
        assert(api.ftruncate(fd, length) == 0 and view[length] == 0, "suite31: clear truncated tail");
        assert(api.lseek(fd, 1, posix.SEEK_SET) == 1 and api.write(fd, "D") == 1 and view[1] == 'D', "suite31: descriptor writes");
        var bytes: [2]u8 = undefined;
        assert(api.read(ro, &bytes) == 2 and mem.eql(u8, &bytes, "AD"), "suite31: descriptor reads");
        const snapshot = api.mmap(0, page, rw, posix.MAP_PRIVATE, ro, page);
        assert(snapshot > 0, "suite31: private");
        const private: [*]volatile u8 = @ptrFromInt(@as(u64, @intCast(snapshot)));
        assert(private[0] == 'B', "suite31: private snapshot");
        private[0] = 'Z';
        assert(api.msync(@intCast(snapshot), page, posix.MS_SYNC) == 0 and alias[0] == 'B', "suite31: private isolation");
        assert(api.munmap(@intCast(snapshot), page) == 0, "suite31: drop private");
        const vmo = cater.native.fileAsVmo(ro);
        assert(vmo > 0 and cater.native.vmoRead(@intCast(vmo), 0, &bytes) == 2 and mem.eql(u8, &bytes, "AD"), "suite31: VMO export");
        assert(cater.native.handleClose(@intCast(vmo)) == 0, "suite31: release snapshot");
        assert(api.fsync(fd) == 0 and api.close(ro) == 0 and api.close(fd) == 0, "suite31: close before unmap");
        assert(api.unlink(mapped_path, 0) == neg(.EBUSY), "suite31: mapping pins file");
        assert(api.msync(base + 1, page, posix.MS_SYNC) == neg(.EINVAL) and api.msync(base, page, 0) == neg(.EINVAL), "suite31: invalid sync");
        assert(api.mmap(base, page, rw, posix.MAP_FIXED | posix.MAP_ANONYMOUS | posix.MAP_PRIVATE, -1, 0) == neg(.EBUSY), "suite31: fixed overlap");
        const pid = api.fork();
        assert(pid >= 0, "suite31: fork");
        if (pid == 0) {
            view[page + 1] = 'F';
            api.exitGroup(0);
        }
        var status: i32 = 0;
        assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0 and alias[1] == 'F', "suite31: fork sharing");
        assert(api.munmap(@intCast(second), page) == 0, "suite31: release second map");
        assert(api.munmap(base + page, page) == 0, "suite31: split");
        assert(api.msync(base, length, posix.MS_SYNC) == neg(.ENOMEM), "suite31: unmapped hole");
        view[2 * page] = 'C';
        assert(api.msync(base + 2 * page, 5, posix.MS_SYNC) == 0, "suite31: offset after split");
        view[2] = 'U';
        assert(api.munmap(base, length) == 0, "suite31: flush on unmap");
    }
    const fd: i32 = @intCast(if (first) api.open(mapped_path, posix.O_RDONLY, 0) else existing);
    var st: posix.Stat = .{};
    assert(fd >= 0 and api.fstat(fd, &st) == 0 and st.st_size == length, "suite31: no tail growth");
    var buf: [length]u8 = undefined;
    var done: usize = 0;
    while (done < buf.len) {
        const n = api.read(fd, buf[done..]);
        assert(n > 0, "suite31: reopen");
        done += @intCast(n);
    }
    assert(api.read(fd, &buf) == 0 and api.close(fd) == 0, "suite31: end of file");
    assert(mem.eql(u8, buf[0..3], "ADU") and mem.eql(u8, buf[page..][0..2], "BF") and buf[2 * page] == 'C' and buf[length - 1] == '!', "suite31: persistent offsets");
    assert(mem.allEqual(u8, buf[3..page], 0) and mem.allEqual(u8, buf[page + 2 .. 2 * page], 0), "suite31: sparse zeros");
    if (!first) {
        assert(api.unlink(mapped_path, 0) == 0 and api.unlink(moved_path, 0) == 0, "suite31: remove");
        assert(api.unlink(archive, posix.AT_REMOVEDIR) == 0, "suite31: mapping cleanup");
    }
    cater.io.writeAll(1, if (first) passed(31) ++ "File mappings saved\n" else passed(31) ++ "File mappings restored\n");
}

// Directory references must survive a move made by another process.
fn checkBases(comptime root: [:0]const u8) void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const directory = posix.O_RDONLY | posix.O_DIRECTORY;
    const remove = posix.AT_REMOVEDIR;
    const name = "a long name.bin";
    const base: i32 = @intCast(api.openat(-42, root.ptr, directory, 0));
    assert(base >= 0 and api.mkdirat(base, "left/", 0o755) == 0 and api.mkdirat(base, "right", 0o755) == 0, "suite32: absolute path and mkdirat");
    const left: i32 = @intCast(api.openat(base, "./left", directory, 0));
    const right: i32 = @intCast(api.openat(left, "../right", directory, 0));
    assert(left >= 0 and right >= 0 and api.mkdirat(left, "child", 0o755) == 0, "suite32: bases");
    const child: i32 = @intCast(api.openat(left, "child", directory, 0));
    assert(child >= 0 and api.fchdir(child) == 0, "suite32: fchdir");
    const create = posix.O_RDWR | posix.O_CREAT | posix.O_EXCL;
    const fd: i32 = @intCast(api.openat(child, name, create, 0o644));
    assert(fd >= 0 and api.write(fd, "abc") == 3, "suite32: exclusive create");
    assert(api.openat(child, name, create | posix.O_TRUNC, 0o644) == neg(.EEXIST), "suite32: exclusive collision");
    var st: posix.Stat = undefined;
    assert(api.fstatat(fd, "", &st, posix.AT_EMPTY_PATH) == 0 and st.st_size == 3, "suite32: empty path");
    const ino = st.st_ino;
    assert(api.fstatat(child, "", &st, 0) == neg(.ENOENT) and api.fstatat(child, name, &st, 1) == neg(.EINVAL), "suite32: stat flags");
    assert(api.fchdir(fd) == neg(.ENOTDIR) and api.openat(fd, ".", directory, 0) == neg(.ENOTDIR), "suite32: regular base");
    assert(api.mkdirat(-42, "bad", 0) == neg(.EBADF) and api.fchdir(-42) == neg(.EBADF), "suite32: bad base");
    assert(api.stat("missing/../" ++ name, &st) == neg(.ENOENT) and api.stat(name ++ "/..", &st) == neg(.ENOTDIR), "suite32: real component walk");
    assert(api.unlinkat(child, name ++ "/", 0) == neg(.ENOTDIR) and api.unlinkat(child, name, 1) == neg(.EINVAL), "suite32: unlink flags");
    assert(api.fstatat(base, "../etc/motd", &st, posix.AT_SYMLINK_NOFOLLOW) == 0, "suite32: ascend from mount");
    assert(api.unlinkat(base, "../tmp", remove) == neg(.EBUSY) and api.mkdirat(child, "..", 0) == neg(.EINVAL), "suite32: protected components");

    // Failed delivery cannot consume records, even through a duplicate.
    var buf: [256]u8 = undefined;
    const copy: i32 = @intCast(api.dup(child));
    const temporary = comptime mem.eql(u8, root, "/tmp");
    const expected: []const []const u8 = if (temporary) &.{ ".", "..", name } else &.{name};
    const short = if (temporary) 23 else 24;
    assert(copy >= 0 and api.getdents64(copy, buf[0..short]) == neg(.EINVAL), "suite32: short buffer");
    assert(api.syscall3(posix.Sys.getdents64, @intCast(child), 0, buf.len) == neg(.EFAULT), "suite32: failed usercopy");
    const n = api.getdents64(copy, &buf);
    assert(n > 0, "suite32: directory records");
    var records: []const u8 = buf[0..@intCast(n)];
    for (expected) |component| {
        const entry = (posix.Dirent.next(&records) catch unreachable) orelse unreachable;
        assert(mem.eql(u8, component, entry.name), "suite32: directory entry order");
    }
    assert(records.len == 0 and api.getdents64(child, &buf) == 0 and api.lseek(child, 0, posix.SEEK_CUR) == expected.len, "suite32: shared cursor");
    assert(api.lseek(copy, 0, posix.SEEK_SET) == 0 and api.getdents64(child, &buf) == n, "suite32: rewind directory");
    assert(api.close(copy) == 0, "suite32: close duplicate");

    // Descriptor exhaustion must fail before any destructive open side effect.
    var occupied: [64]i32 = undefined;
    var used: usize = 0;
    while (used < occupied.len) {
        const dup = api.dup(fd);
        if (dup < 0) break;
        occupied[used] = @intCast(dup);
        used += 1;
    }
    assert(api.openat(child, name, posix.O_WRONLY | posix.O_TRUNC, 0) == neg(.EMFILE), "suite32: table full");
    for (occupied[0..used]) |extra| _ = api.close(extra);
    assert(api.fstat(fd, &st) == 0 and st.st_size == 3 and api.close(fd) == 0, "suite32: no truncation");

    const pid = api.fork();
    assert(pid >= 0, "suite32: fork");
    if (pid == 0) {
        if (api.stat(name, &st) != 0 or st.st_ino != ino) api.exitGroup(1);
        if (api.renameat2(base, "left", right, "moved", posix.RENAME_NOREPLACE) != 0) api.exitGroup(2);
        if (api.fchdir(base) != 0) api.exitGroup(3);
        api.exitGroup(0);
    }
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid and status == 0, "suite32: child move");
    const moved = root ++ "/right/moved/child";
    assert(api.getcwd(buf[0..2]) == neg(.ERANGE) and api.getcwd(&buf) == moved.len + 1 and mem.eql(u8, buf[0..moved.len], moved), "suite32: cwd follows ancestor");
    assert(api.stat(name, &st) == 0 and st.st_ino == ino and api.fstatat(left, "child/" ++ name, &st, 0) == 0 and st.st_ino == ino, "suite32: retained paths");
    assert(api.renameat2(child, name, right, "saved", 0) == 0 and api.unlinkat(right, "saved", 0) == 0, "suite32: two bases");
    assert(api.close(child) == 0 and api.unlinkat(left, "child", remove) == neg(.EBUSY), "suite32: cwd pins directory");
    assert(api.chdir("../../..") == 0 and api.getcwd(&buf) == root.len + 1 and mem.eql(u8, buf[0..root.len], root), "suite32: updated parent chain");
    assert(api.unlinkat(left, "child", remove) == 0 and api.close(left) == 0 and api.unlinkat(right, "moved", remove) == 0, "suite32: remove moved");
    assert(api.close(right) == 0 and api.unlinkat(base, "right", remove) == 0 and api.close(base) == 0 and api.chdir("..") == 0, "suite32: release bases");
}

/// Exercise directories.
pub fn checkDirectories() void {
    checkBases("/tmp");
    checkBases("/data");
    const api = cater.posix;
    var st: posix.Stat = undefined;
    assert(api.stat("/dev/../bin/../etc/motd", &st) == 0, "suite32: device and initrd parents");
    // Build a path longer than one syscall argument without ever flattening it.
    const part = "long-name-long-name-long-name-long-name-long-name-long-name-long-name-long-name-long-name-";
    assert(api.chdir("/tmp") == 0, "suite32: long root");
    for (0..3) |_| assert(api.mkdir(part, 0o755) == 0 and api.chdir(part) == 0, "suite32: long path");
    var buf: [512]u8 = undefined;
    const long_path = "/tmp/" ++ part ++ "/" ++ part ++ "/" ++ part;
    assert(api.getcwd(buf[0..256]) == posix.negErrno(.ERANGE) and api.getcwd(&buf) == long_path.len + 1, "suite32: long cwd length");
    assert(mem.eql(u8, buf[0..long_path.len], long_path) and api.mkdir("leaf", 0o755) == 0, "suite32: long cwd remains usable");
    assert(api.unlink("leaf", posix.AT_REMOVEDIR) == 0, "suite32: leaf cleanup");
    for (0..3) |_| assert(api.chdir("..") == 0 and api.unlink(part, posix.AT_REMOVEDIR) == 0, "suite32: long cleanup");
    assert(api.chdir("/") == 0, "suite32: restore cwd");
    cater.io.writeAll(1, passed(32) ++ "Directory descriptors and moved working directories\n");
}

/// Exercise tools.
pub fn checkTools() void {
    const api = cater.posix;
    const src = "/tmp/input";
    const dest = "/data/saved tree";
    const name = "long \xc3\xa9 sample.bin";
    const original = src ++ "/sub/" ++ name;
    const saved = dest ++ "/sub/" ++ name;
    const create = posix.O_CREAT | posix.O_EXCL | posix.O_WRONLY;
    var st: posix.Stat = undefined;
    const first = api.stat(dest, &st) == posix.negErrno(.ENOENT);
    assert(api.mkdir(src, 0o755) == 0 and api.mkdir(src ++ "/sub", 0o755) == 0, "suite33: tree");
    var data: [8209]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @truncate(i * 17);
    const input: i32 = @intCast(api.open(original, create, 0o644));
    assert(input >= 0 and api.write(input, &data) == data.len and api.close(input) == 0, "suite33: binary source");
    const empty: i32 = @intCast(api.open(src ++ "/empty", create, 0o644));
    assert(empty >= 0 and api.close(empty) == 0, "suite33: empty file");
    if (first) {
        tool(&.{ "/bin/cp", "-r", src, dest }, 0, "");
        tool(&.{ "/bin/cp", "-r", src, src ++ "/sub/../bad" }, 1, "CopyIntoSelf");
        tool(&.{ "/bin/cp", "-n", src ++ "/empty", saved }, 1, "AlreadyExists");
        tool(&.{ "/bin/cp", saved, dest ++ "/SUB/" ++ name }, 1, "SameFile");
        // A busy replacement fails after staging. The target and parent survive intact.
        const held: i32 = @intCast(api.open(saved, posix.O_RDONLY, 0));
        assert(held >= 0, "suite33: open target");
        tool(&.{ "/bin/cp", src ++ "/empty", saved }, 1, "TargetBusy");
        assert(api.close(held) == 0, "suite33: close target");
    }
    tool(&.{ "/bin/cmp", original, saved }, 0, "");
    tool(&.{ "/bin/cmp", src ++ "/empty", dest ++ "/empty" }, 0, "");
    tool(&.{ "/bin/find", dest, "-name", name }, 0, saved ++ "\n");
    tool(&.{ "/bin/cp", saved, "/tmp" }, 0, "");
    const copy = "/tmp/" ++ name;
    const fd: i32 = @intCast(api.open(copy, posix.O_WRONLY, 0));
    assert(fd >= 0 and api.lseek(fd, 8192, posix.SEEK_SET) == 8192 and api.write(fd, "!") == 1 and api.close(fd) == 0, "suite33: change third block");
    tool(&.{ "/bin/cmp", saved, copy }, 1, "differ: byte 8193");
    tool(&.{ "/bin/cp", src ++ "/empty", copy }, 0, "");
    tool(&.{ "/bin/cmp", copy, saved }, 1, "EOF on");
    tool(&.{ "/bin/cmp", src, saved }, 2, "NotRegular");
    assert(api.unlink(copy, 0) == 0, "suite33: remove copy");
    inline for (.{ src, dest }) |path| {
        if (!first or mem.eql(u8, path, src)) {
            assert(api.unlink(path ++ "/sub/" ++ name, 0) == 0 and api.unlink(path ++ "/empty", 0) == 0, "suite33: remove files");
            assert(api.unlink(path ++ "/sub", posix.AT_REMOVEDIR) == 0 and api.unlink(path, posix.AT_REMOVEDIR) == 0, "suite33: no temporary entries");
        }
    }
    cater.io.writeAll(1, if (first) passed(33) ++ "File tools saved\n" else passed(33) ++ "File tools restored and cleaned\n");
}

// The parent keeps both translations installed while a child shortens the
// file. Neither address may continue to expose a retired cache frame.
/// Exercise resizing.
pub fn checkResizing() void {
    const api = cater.posix;
    const neg = posix.negErrno;
    const path = "/data/resize.bin";
    const page = 4096;
    const rw = posix.PROT_READ | posix.PROT_WRITE;
    const fd: i32 = @intCast(api.open(path, posix.O_CREAT | posix.O_EXCL | posix.O_RDWR, 0o644));
    const ro: i32 = @intCast(api.open(path, posix.O_RDONLY, 0));
    assert(fd >= 0 and ro >= 0, "suite34: descriptors");
    assert(api.ftruncate(-1, 5) == neg(.EBADF) and api.ftruncate(ro, 5) == neg(.EINVAL), "suite34: bad descriptor");
    assert(api.ftruncate(fd, -1) == neg(.EINVAL) and api.truncate(path, 1 << 32) == neg(.EFBIG), "suite34: length bounds");
    assert(api.truncate("/etc/motd", 0) == neg(.EROFS) and api.truncate("/tmp", 0) == neg(.EISDIR), "suite34: target kinds");

    // Reserving one GiB on an empty file must not allocate one GiB of RAM.
    const span = 1 << 30;
    const mapped = api.mmap(0, span, rw, posix.MAP_SHARED, fd, 0);
    const alias_map = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, ro, 2 * page);
    assert(mapped > 0 and alias_map > 0, "suite34: empty shared reservations");
    const base: u64 = @intCast(mapped);
    const alias_base: u64 = @intCast(alias_map);
    const bytes: [*]volatile u8 = @ptrFromInt(base);
    const alias: *const volatile u8 = @ptrFromInt(alias_base);
    var status: [4]u8 = undefined;
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.allEqual(u8, &status, 0), "suite34: lazy start");
    assert(api.mincore(base + 1, page, &status) == neg(.EINVAL) and api.mincore(base, span, &status) == neg(.EINVAL), "suite34: mincore arguments");
    assert(api.syscall3(posix.Sys.mincore, base, page, 0) == neg(.EFAULT), "suite34: bad vector");
    const sink: i32 = @intCast(api.open("/dev/null", posix.O_WRONLY, 0));
    assert(sink >= 0 and api.writeRaw(sink, base, 1) == neg(.EFAULT), "suite34: usercopy past EOF");
    assert(api.lseek(fd, 37, posix.SEEK_SET) == 37 and api.ftruncate(fd, 2 * page + 3) == 0 and api.lseek(fd, 0, posix.SEEK_CUR) == 37, "suite34: grow keeps position");
    assert(api.writeRaw(sink, base + 2 * page, 1) == 1, "suite34: load via usercopy");
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.eql(u8, &status, &.{ 0, 0, 1, 0 }), "suite34: selective residency");
    const motd: i32 = @intCast(api.open("/etc/motd", posix.O_RDONLY, 0));
    assert(motd >= 0 and api.readRaw(motd, base, 1) == 1 and api.close(motd) == 0 and bytes[0] == 'W', "suite34: store via usercopy");
    bytes[page] = 'P';
    bytes[page + 2] = 'X';
    bytes[2 * page] = 'A';
    bytes[2 * page + 8] = 'X';
    assert(alias.* == 'A', "suite34: shared alias");
    assert(api.ftruncate(fd, 0xffff_ffff) == neg(.ENOSPC) and bytes[2 * page] == 'A', "suite34: no-space retry");
    var st: posix.Stat = undefined;
    assert(api.fstat(fd, &st) == 0 and st.st_size == 2 * page + 3, "suite34: unchanged size");
    const appender: i32 = @intCast(api.open(path, posix.O_APPEND | posix.O_WRONLY, 0));
    assert(appender >= 0 and api.write(appender, "abcdef") == 6 and api.close(appender) == 0, "suite34: append through EOF");
    assert(bytes[2 * page + 8] == 'f' and alias.* == 'A', "suite34: append beats padding");
    const child = api.fork();
    assert(child >= 0, "suite34: fork");
    if (child == 0) {
        if (alias.* != 'A' or bytes[page] != 'P') api.exitGroup(1);
        bytes[1] = 'C';
        if (api.truncate(path, page + 2) != 0) api.exitGroup(2);
        api.exitGroup(0);
    }
    var result: i32 = -1;
    assert(api.wait4(@intCast(child), &result, 0) == child and result == 0 and bytes[1] == 'C', "suite34: fork shrink");
    assert(api.mincore(base, 4 * page, &status) == 0 and mem.eql(u8, &status, &.{ 1, 0, 0, 0 }), "suite34: revoke parent");
    assert(api.mincore(alias_base, page, &status) == 0 and status[0] == 0, "suite34: revoke independent alias");
    assert(bytes[page] == 'P' and bytes[page + 2] == 0 and api.writeRaw(sink, alias_base, 1) == neg(.EFAULT), "suite34: prefix and EOF");
    const victim = api.fork();
    assert(victim >= 0, "suite34: fault child");
    if (victim == 0) api.exitGroup(alias.*);
    assert(api.wait4(@intCast(victim), &result, 0) == victim and result & 0x7f == posix.SIGBUS, "suite34: SIGBUS past EOF");
    bytes[page + 9] = '!';
    assert(api.ftruncate(fd, 3 * page) == 0 and bytes[page + 9] == 0 and alias.* == 0, "suite34: regrow clears padding and retired page");
    const reset: i32 = @intCast(api.open(path, posix.O_TRUNC | posix.O_WRONLY, 0));
    assert(reset >= 0 and api.close(reset) == 0 and api.mincore(base, 4 * page, &status) == 0 and mem.allEqual(u8, &status, 0), "suite34: open truncate");
    assert(api.write(fd, "Z") == 1 and bytes[0] == 0 and bytes[37] == 'Z', "suite34: regrow by sparse write");
    assert(api.close(sink) == 0 and api.close(ro) == 0 and api.close(fd) == 0, "suite34: close");
    assert(api.munmap(alias_base, page) == 0 and api.munmap(base, span) == 0, "suite34: detach sparse views");
    assert(api.mincore(base, page, &status) == neg(.ENOMEM) and api.unlink(path, 0) == 0, "suite34: unmapped");
    tool(&.{ "/bin/truncate", "-s", "8193", path }, 0, "");
    tool(&.{ "/bin/mmap", "--probe", path, "8192" }, 0, "pages=3 resident=0->1 offset=8192 value=0x00");
    tool(&.{ "/bin/truncate", "-s", "-1", path }, 2, "nonnegative");
    assert(api.stat(path, &st) == 0 and st.st_size == 8193 and api.unlink(path, 0) == 0, "suite34: tool cleanup");
    tool(&.{ "/bin/truncate", "-s", "100", "/tmp/resize" }, 0, "");
    assert(api.truncate("/tmp/resize", 10) == 0 and api.stat("/tmp/resize", &st) == 0 and st.st_size == 10 and api.unlink("/tmp/resize", 0) == 0, "suite34: RAM resize");
    cater.io.writeAll(1, passed(34) ++ "Live resize, remote invalidation and SIGBUS\n");
}

// Force replacement of dirty pages while a second view still maps the
// oldest page. Both boots verify every marker, including the partial tail.
/// Exercise paging.
pub fn checkPaging() void {
    const api = cater.posix;
    const page = 4096;
    const count = 73;
    const length = (count - 1) * page + 17;
    const name = "/data/paging.bin";
    var st: posix.Stat = undefined;
    const first = api.stat(name, &st) == posix.negErrno(.ENOENT);
    const fd: i32 = @intCast(api.open(name, posix.O_RDWR | posix.O_CREAT, 0o644));
    assert(fd >= 0, "suite35: open");
    if (first) assert(api.ftruncate(fd, length) == 0, "suite35: grow");
    assert(api.fstat(fd, &st) == 0 and st.st_size == length, "suite35: file length");
    const addr = api.mmap(0, length, posix.PROT_READ | posix.PROT_WRITE, posix.MAP_SHARED, fd, 0);
    const alias_addr = api.mmap(0, page, posix.PROT_READ, posix.MAP_SHARED, fd, 0);
    assert(addr > 0 and alias_addr > 0, "suite35: views");
    const base: u64 = @intCast(addr);
    const alias_base: u64 = @intCast(alias_addr);
    const view: [*]volatile u8 = @ptrFromInt(base);
    const alias: *const volatile u8 = @ptrFromInt(alias_base);
    var vec: [count]u8 = undefined;
    assert(api.mincore(base, length, &vec) == 0 and mem.allEqual(u8, &vec, 0), "suite35: sparse start");
    var before: posix.Rusage = undefined;
    var loaded: posix.Rusage = undefined;
    var hit: posix.Rusage = undefined;
    assert(api.getrusage(posix.RUSAGE_THREAD, &before) == 0, "suite35: initial faults");
    assert(alias.* == @as(u8, if (first) 0 else 1), "suite35: first page alias");
    assert(api.getrusage(posix.RUSAGE_THREAD, &loaded) == 0 and loaded.ru_majflt == before.ru_majflt + 1, "suite35: storage fault");
    assert(view[0] == alias.*, "suite35: cached alias");
    assert(api.getrusage(posix.RUSAGE_THREAD, &hit) == 0 and hit.ru_majflt == loaded.ru_majflt and hit.ru_minflt > loaded.ru_minflt, "suite35: cache fault");
    for (0..count) |i| {
        const marker: u8 = @intCast(i + 1);
        if (first) view[i * page] = marker;
        assert(view[i * page] == marker and view[i * page + 1] == 0, "suite35: forward pass");
    }
    assert(api.mincore(base, length, &vec) == 0 and vec[0] == 0 and mem.countScalar(u8, &vec, 1) == 64, "suite35: bounded working set");
    assert(api.mincore(alias_base, page, &vec) == 0 and vec[0] == 0 and alias.* == 1, "suite35: alias revoked and refaulted");
    if (first) view[length - 1] = '!';
    assert(view[length - 1] == '!' and view[length] == 0, "suite35: partial page");
    var i: usize = count;
    while (i > 0) {
        i -= 1;
        assert(view[page * i] == i + 1, "suite35: dirty eviction survived");
    }
    assert(api.fdatasync(fd) == 0 and api.close(fd) == 0, "suite35: sync and close");
    assert(api.munmap(alias_base, page) == 0 and api.munmap(base + page, page) == 0, "suite35: split");
    assert(api.mincore(base, 3 * page, &vec) == posix.negErrno(.ENOMEM), "suite35: hole");
    // Reaching the far end after a split must keep the original file offset.
    assert(view[length - 1] == '!' and view[2 * page] == 3, "suite35: split offset");
    assert(api.munmap(base, page) == 0 and api.munmap(base + 2 * page, length - 2 * page) == 0, "suite35: unmap");
    if (!first) assert(api.unlink(name, 0) == 0, "suite35: cleanup");
    cater.io.writeAll(1, if (first) passed(35) ++ "Paging saved (73 pages, 64 resident)\n" else passed(35) ++ "Paging restored and cleaned (73 pages, 64 resident)\n");
}
