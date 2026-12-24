//! Host maintenance for Cater builds. Scan only individual regular
//! files inside Zig's local output and manifest directories. Run after builds have stopped.
//! Never recurse, follow links, or accept a caller-supplied directory.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const artifacts = @import("artifacts.zig");

const Output = struct {
    name: []const u8,
    companions: []const []const u8 = &.{},
    keep: usize = 2,
    archive: bool = false,
};

const archive_names = [_][]const u8{ "cater-riscv64.img", "cater-riscv64-ktest.img", "cater-aarch64.img", "cater-aarch64-ktest.img", "cater-x86_64.img", "cater-x86_64-ktest.img", "initrd.tar" };
const outputs = blk: {
    const target_names = artifacts.user_apps ++ [_][]const u8{ "cater.elf", "cater-ktest.elf", "cater-sbi.elf", "musl-test", "dynamic-test", "glibc-test", "libplugin.so", "libcounter.so" };
    const tools = [_][]const u8{ artifacts.console.name, "qemu-runner", "fatcheck", "extcheck", "mktar", "mkimage", "test", "root", "configurer", "prune" };
    var list: [archive_names.len + target_names.len + 2 * tools.len]Output = undefined;
    for (archive_names, 0..) |name, i| list[i] = .{ .name = name, .archive = true };
    for (target_names, archive_names.len..) |name, i| {
        list[i] = .{ .name = name, .companions = &.{name ++ "_zcu.o"} };
    }
    for (tools, 0..) |name, i| {
        const k = archive_names.len + target_names.len + 2 * i;
        // Zig test with an explicit -Mroot emits root instead of test.
        const suite = mem.eql(u8, name, "test") or mem.eql(u8, name, "root");
        const limit = if (suite) artifacts.host_tests.len else 2;
        list[k] = .{ .name = name, .companions = &.{name ++ "_zcu.o"}, .keep = limit };
        list[k + 1] = .{ .name = name ++ ".exe", .companions = &.{ name ++ "_zcu.obj", name ++ ".pdb" }, .keep = limit };
    }
    break :blk list;
};

const Stamp = struct {
    modified: i96,
    size: u64,

    fn read(io: Io, dir: Io.Dir, name: []const u8) !?Stamp {
        const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (st.kind != .file) return null;
        return .{ .modified = st.mtime.toNanoseconds(), .size = st.size };
    }

    fn remove(self: Stamp, io: Io, dir: Io.Dir, name: []const u8, result: *Result, dry: bool) !void {
        if (!dry) {
            const latest = try read(io, dir, name) orelse return error.CacheChanged;
            if (latest.modified != self.modified or latest.size != self.size)
                return error.CacheChanged;
            try dir.deleteFile(io, name);
        }
        result.bytes += self.size;
        result.files += 1;
    }
};

const Candidate = struct {
    hash: [32]u8,
    kind: usize,
    primary: Stamp,
    companions: [2]?Stamp = @splat(null),

    fn newer(_: void, a: Candidate, b: Candidate) bool {
        if (a.primary.modified != b.primary.modified) return a.primary.modified > b.primary.modified;
        return mem.order(u8, &a.hash, &b.hash) == .gt;
    }
};

const Result = struct { files: usize = 0, bytes: u64 = 0 };

fn isHash(name: []const u8) bool {
    if (name.len != 32) return false;
    for (name) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

const Cache = std.Build.Cache;
const Manifest = struct { name: Cache.HexDigest, stamp: Stamp };
const Live = std.AutoHashMapUnmanaged(Cache.HexDigest, Manifest);

// Zig can accept a manifest hit without checking that the output still exists.
// Reconstruct the public Cache.Manifest output name, without opening input paths.
fn outputHash(name: []const u8, contents: []const u8) !Cache.HexDigest {
    const File = Cache.Manifest.File;
    var input: Cache.BinDigest = undefined;
    _ = try std.fmt.hexToBytes(&input, name);
    var hash: Cache.HashHelper = .{};
    hash.hasher.update(&input);
    var pos: usize = 0;
    while (pos + 1 < contents.len) {
        const off: File.Offset = @fromBackingInt(@intCast(pos));
        const record = try off.getFallibleConst(contents);
        const path = try off.pathFallible(contents);
        hash.hasher.update(&record.digest);
        pos += File.sizeOf(path.len);
    }
    if (pos + 1 != contents.len or contents[pos] != 0) return error.InvalidManifest;
    return hash.final();
}

fn protectOutputs(io: Io, alloc: mem.Allocator, manifests: Io.Dir, live: *Live) !void {
    var iter = manifests.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !isHash(entry.name)) continue;
        const file = try manifests.openFile(io, entry.name, .{ .follow_symlinks = false });
        defer file.close(io);
        const length = try file.length(io);
        if (length == 0) continue;
        if (length > 16 * 1024 * 1024) return error.InvalidManifest;
        const bytes = try alloc.alloc(u8, @intCast(length));
        defer alloc.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != length) return error.CacheChanged;
        const stamp = try Stamp.read(io, manifests, entry.name) orelse return error.CacheChanged;
        try live.putNoClobber(alloc, try outputHash(entry.name, bytes), .{
            .name = entry.name[0..32].*,
            .stamp = stamp,
        });
    }
}

const Options = struct {
    dry: bool = false,
    running: ?Cache.HexDigest = null,
};

fn prune(io: Io, alloc: mem.Allocator, root: Io.Dir, manifests: ?Io.Dir, options: Options) !Result {
    const dry = options.dry;
    var live: Live = .empty;
    defer live.deinit(alloc);
    if (manifests) |dir| try protectOutputs(io, alloc, dir, &live);
    var files: std.ArrayList(Candidate) = .empty;
    defer files.deinit(alloc);
    var dirs = root.iterate();
    while (try dirs.next(io)) |entry| {
        if (entry.kind != .directory or !isHash(entry.name)) continue;
        const dir = try root.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var iter = dir.iterate();
        while (try iter.next(io)) |file| {
            if (file.kind != .file) continue;
            const kind = for (outputs, 0..) |output, i| {
                if (mem.eql(u8, output.name, file.name)) break i;
            } else continue;
            var candidate: Candidate = .{
                .hash = entry.name[0..32].*,
                .kind = kind,
                .primary = try Stamp.read(io, dir, file.name) orelse continue,
            };
            for (outputs[kind].companions, 0..) |name, i| {
                candidate.companions[i] = try Stamp.read(io, dir, name);
            }
            try files.append(alloc, candidate);
        }
    }

    mem.sort(Candidate, files.items, {}, Candidate.newer);
    var retained: [outputs.len]usize = @splat(0);
    var result: Result = .{};
    for (files.items) |file| {
        const output = outputs[file.kind];
        if (retained[file.kind] < output.keep) {
            retained[file.kind] += 1;
            continue;
        }
        // The cleaner may have been invoked from an older checkout.
        // Never unlink its executable or companions, even on a cache miss.
        if (options.running) |hash| if (mem.eql(u8, &hash, &file.hash)) continue;
        if (live.get(file.hash)) |manifest| {
            // Each archive has its own run step keyed by the exact input paths.
            // Retire that step first so a future checkout can regenerate it.
            // Keep compiler outputs referenced by any configuration or test root.
            if (!output.archive) continue;
            try manifest.stamp.remove(io, manifests.?, &manifest.name, &result, dry);
        }
        const dir = try root.openDir(io, &file.hash, .{ .follow_symlinks = false });
        defer dir.close(io);
        try file.primary.remove(io, dir, output.name, &result, dry);
        for (output.companions, 0..) |name, i| {
            if (file.companions[i]) |stamp| try stamp.remove(io, dir, name, &result, dry);
        }
    }
    return result;
}

/// Preview or remove superseded build outputs from the default project cache.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const dry = args.len == 2 and mem.eql(u8, args[1], "--dry-run");
    if (!dry and args.len != 1) return error.InvalidArguments;
    const cache = try Io.Dir.cwd().openDir(io, ".zig-cache", .{ .follow_symlinks = false });
    defer cache.close(io);
    const root = try cache.openDir(io, "o", .{ .iterate = true, .follow_symlinks = false });
    defer root.close(io);
    const manifests = try cache.openDir(io, "h", .{ .iterate = true, .follow_symlinks = false });
    defer manifests.close(io);
    const directory = try std.process.executableDirPathAlloc(io, init.arena.allocator());
    const hash = std.fs.path.basename(directory);
    const result = try prune(io, init.gpa, root, manifests, .{
        .dry = dry,
        .running = if (isHash(hash)) hash[0..32].* else null,
    });
    std.debug.print("{s} {d} cached build files ({d} bytes)\n", .{
        if (dry) "Would remove" else "Removed", result.files, result.bytes,
    });
}

test "keep two builds per output and ignore data disks, tools and nested paths" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const first = "00000000000000000000000000000000";
    for ([_][]const u8{ first, "11111111111111111111111111111111", "22222222222222222222222222222222", "33333333333333333333333333333333", "m16-qemu", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |hash| {
        const dir = try tmp.dir.createDirPathOpen(io, hash, .{});
        defer dir.close(io);
        for (archive_names) |name| try dir.writeFile(io, .{ .sub_path = name, .data = "boot" });
        try dir.writeFile(io, .{ .sub_path = "cater-fat32.img", .data = "keep" });
    }
    try tmp.dir.createDirPath(io, first ++ "/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = first ++ "/nested/initrd.tar", .data = "keep" });
    const preview = try prune(io, t.allocator, tmp.dir, null, .{ .dry = true });
    try t.expectEqual(2 * archive_names.len, preview.files);
    try t.expectEqual(8 * archive_names.len, preview.bytes);
    try t.expectEqual(preview, try prune(io, t.allocator, tmp.dir, null, .{}));
    try t.expectEqual(0, (try prune(io, t.allocator, tmp.dir, null, .{})).files);
    for ([_][]const u8{ first ++ "/cater-fat32.img", first ++ "/nested/initrd.tar", "m16-qemu/initrd.tar" }) |path| {
        try t.expectEqual(4, (try tmp.dir.statFile(io, path, .{})).size);
    }
}

test "retire exact companion files with their binary and retain test roots" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const hashes = [_][]const u8{ "00000000000000000000000000000000", "11111111111111111111111111111111", "22222222222222222222222222222222" };
    const preserved = [_][]const u8{ "test.exe", "test.pdb", "cp_zcu.o", "other.pdb" };
    for (hashes) |hash| {
        const dir = try tmp.dir.createDirPathOpen(io, hash, .{});
        defer dir.close(io);
        for ([_][]const u8{ "utest", "utest_zcu.o", "fatcheck.exe", "fatcheck.pdb", "fatcheck_zcu.obj" }) |name| {
            try dir.writeFile(io, .{ .sub_path = name, .data = "old" });
        }
        for (preserved) |name| try dir.writeFile(io, .{ .sub_path = name, .data = "keep" });
    }
    const preview = try prune(io, t.allocator, tmp.dir, null, .{ .dry = true });
    try t.expectEqual(Result{ .files = 5, .bytes = 15 }, preview);
    try t.expectEqual(preview, try prune(io, t.allocator, tmp.dir, null, .{}));
    try t.expectEqual(Result{}, try prune(io, t.allocator, tmp.dir, null, .{ .dry = true }));
    for (hashes) |hash| {
        const dir = try tmp.dir.openDir(io, hash, .{});
        defer dir.close(io);
        for (preserved) |name| try t.expectEqual(4, (try dir.statFile(io, name, .{})).size);
    }
}

test "protect a live compiler output and invalidate only the retired archive manifest" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const h = try tmp.dir.createDirPathOpen(io, "h", .{ .open_options = .{ .iterate = true } });
    defer h.close(io);
    const o = try tmp.dir.createDirPathOpen(io, "o", .{ .open_options = .{ .iterate = true } });
    defer o.close(io);
    const names = [_][]const u8{ "11111111111111111111111111111111", "22222222222222222222222222222222" };
    const File = Cache.Manifest.File;
    var record: [File.sizeOf(1) + 1]u8 = @splat(0);
    record[@offsetOf(File, "path_start")] = 'a';
    try t.expectError(error.InvalidManifest, outputHash(names[0], record[0 .. record.len - 1]));
    for (names, [_][]const u8{ "utest", "initrd.tar" }) |name, output| {
        try h.writeFile(io, .{ .sub_path = name, .data = &record });
        const hash = try outputHash(name, &record);
        const dir = try o.createDirPathOpen(io, &hash, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = output, .data = "old" });
    }
    for ([_][]const u8{ "ffffffffffffffffffffffffffffffff", "fffffffffffffffffffffffffffffffe" }) |name| {
        const dir = try o.createDirPathOpen(io, name, .{});
        defer dir.close(io);
        for ([_][]const u8{ "utest", "initrd.tar" }) |output| {
            try dir.writeFile(io, .{ .sub_path = output, .data = "new" });
        }
    }
    const preview = try prune(io, t.allocator, o, h, .{ .dry = true });
    try t.expectEqual(Result{ .files = 2, .bytes = 3 + record.len }, preview);
    try t.expectEqual(preview, try prune(io, t.allocator, o, h, .{}));
    try t.expectEqual(Result{}, try prune(io, t.allocator, o, h, .{ .dry = true }));
    try t.expectEqual(record.len, (try h.statFile(io, names[0], .{})).size);
    try t.expectError(error.FileNotFound, h.statFile(io, names[1], .{}));
    const dir = try o.openDir(io, &try outputHash(names[0], &record), .{});
    defer dir.close(io);
    try t.expectEqual(3, (try dir.statFile(io, "utest", .{})).size);
}

test "keep the running cleaner and named test roots while retiring old build tools" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const hashes = [_][]const u8{
        "00000000000000000000000000000000",
        "11111111111111111111111111111111",
        "22222222222222222222222222222222",
        "33333333333333333333333333333333",
    };
    const tools = [_][]const u8{
        "configurer", "configurer_zcu.o", "configurer.exe", "configurer.pdb", "configurer_zcu.obj",
        "prune",      "prune_zcu.o",      "prune.exe",      "prune.pdb",      "prune_zcu.obj",
    };
    const other = [_][]const u8{ "root.exe", "root.pdb", "root_zcu.obj", "root", "root_zcu.o", "configurer.txt" };
    for (hashes) |name| {
        const dir = try tmp.dir.createDirPathOpen(io, name, .{});
        defer dir.close(io);
        for (tools ++ other) |file| try dir.writeFile(io, .{ .sub_path = file, .data = "x" });
    }
    const running = hashes[0][0..32].*;
    const preview = try prune(io, t.allocator, tmp.dir, null, .{ .dry = true, .running = running });
    try t.expectEqual(Result{ .files = tools.len, .bytes = tools.len }, preview);
    try t.expectEqual(preview, try prune(io, t.allocator, tmp.dir, null, .{ .running = running }));
    try t.expectEqual(Result{}, try prune(io, t.allocator, tmp.dir, null, .{ .dry = true, .running = running }));
    for (hashes) |name| {
        const dir = try tmp.dir.openDir(io, name, .{});
        defer dir.close(io);
        for (other) |file| try t.expectEqual(1, (try dir.statFile(io, file, .{})).size);
        if (mem.eql(u8, name, &running)) {
            for (tools) |file| try t.expectEqual(1, (try dir.statFile(io, file, .{})).size);
        }
    }
}
