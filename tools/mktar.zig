//! Pure-Zig deterministic USTAR Initrd archive builder (`tools/mktar.zig`).
//!
//! Packs directories, host files (such as cross-compiled U-mode ELF binaries),
//! and inline text assets into a reproducible POSIX USTAR `.tar` archive using
//! Zig 0.17.1's `std.tar.Writer` (`mtime = 0`), requiring zero external tools.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;

const arch = @import("guest").arch;
const interpreter = "lib/ld-musl-" ++ @tagName(arch) ++ ".so.1";

/// Single entry specification passed into `buildArchive`.
pub const TarEntrySpec = union(enum) {
    dir: []const u8,
    file: struct {
        tar_path: []const u8,
        data: []const u8,
        mode: u32,
    },
};

/// Host CLI entry point.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var out_path: ?[]const u8 = null;
    var entries: std.ArrayList(TarEntrySpec) = .empty;
    const cwd = Io.Dir.cwd();
    const read_limit: Io.Limit = .limited(32 * 1024 * 1024);

    var idx: usize = 1;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (mem.eql(u8, arg, "--out") and idx + 1 < args.len) {
            idx += 1;
            out_path = args[idx];
        } else if (mem.eql(u8, arg, "--dir") and idx + 1 < args.len) {
            idx += 1;
            try entries.append(arena, .{ .dir = stripLeadingSlash(args[idx]) });
        } else if (mem.eql(u8, arg, "--file") and idx + 1 < args.len) {
            idx += 1;
            const spec = args[idx];
            const eq = mem.indexOfScalar(u8, spec, '=') orelse {
                std.debug.print("mktar: --file expects <tar_path>=<host_path>, got: {s}\n", .{spec});
                return error.InvalidArguments;
            };
            const tar_path = stripLeadingSlash(spec[0..eq]);
            const host_path = spec[eq + 1 ..];
            const data = try cwd.readFileAlloc(io, host_path, arena, read_limit);
            const mode: u32 = if (mem.startsWith(u8, tar_path, "bin/")) 0o755 else 0o644;
            try entries.append(arena, .{ .file = .{
                .tar_path = tar_path,
                .data = data,
                .mode = mode,
            } });
        } else if ((mem.eql(u8, arg, "--busybox") or mem.eql(u8, arg, "--alpine")) and idx + 1 < args.len) {
            const binaries: []const LinuxBinary = if (mem.eql(u8, arg, "--busybox")) &.{.busybox} else &.{ .musl, .alpine_busybox };
            idx += 1;
            const layer = try cwd.readFileAlloc(io, args[idx], arena, read_limit);
            for (binaries) |binary| {
                var source = Io.Reader.fixed(layer);
                var window: [std.compress.flate.max_window_len]u8 = undefined;
                var gzip = std.compress.flate.Decompress.init(&source, .gzip, &window);
                try entries.append(arena, .{ .file = .{
                    .tar_path = binary.destination(),
                    .data = try binary.read(arena, &gzip.reader),
                    .mode = 0o755,
                } });
            }
        } else if (mem.eql(u8, arg, "--inline") and idx + 1 < args.len) {
            idx += 1;
            const spec = args[idx];
            const eq = mem.indexOfScalar(u8, spec, '=') orelse {
                std.debug.print("mktar: --inline expects <tar_path>=<content>, got: {s}\n", .{spec});
                return error.InvalidArguments;
            };
            const tar_path = stripLeadingSlash(spec[0..eq]);
            const content = spec[eq + 1 ..];
            try entries.append(arena, .{ .file = .{
                .tar_path = tar_path,
                .data = content,
                .mode = 0o644,
            } });
        } else {
            std.debug.print("mktar: unknown or incomplete argument: {s}\n", .{arg});
            return error.InvalidArguments;
        }
    }

    const out = out_path orelse {
        std.debug.print(
            "usage: mktar --out <initrd.tar> [--dir <path>] [--file <tar>=<host>] [--inline <tar>=<text>] [--busybox <rootfs.tar.gz>] [--alpine <rootfs.tar.gz>]\n",
            .{},
        );
        return error.MissingArguments;
    };

    const archive = try buildArchive(arena, entries.items);

    const out_file = try cwd.createFile(io, out, .{});
    defer out_file.close(io);
    var write_buf: [16 * 1024]u8 = undefined;
    var fw = out_file.writer(io, &write_buf);
    try fw.interface.writeAll(archive);
    try fw.flush();
}

/// Serializes `entries` into a deterministic USTAR archive byte buffer.
pub fn buildArchive(allocator: mem.Allocator, entries: []const TarEntrySpec) ![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var tw = std.tar.Writer{
        .underlying_writer = &aw.writer,
    };

    for (entries) |entry| {
        switch (entry) {
            .dir => |dir_path| {
                if (dir_path.len == 0) continue;
                try tw.writeDir(dir_path, .{ .mode = 0o755, .mtime = 0 });
            },
            .file => |f| {
                try tw.writeFileBytes(f.tar_path, f.data, .{ .mode = f.mode, .mtime = 0 });
            },
        }
    }

    try tw.finishPedantically();
    return try aw.toOwnedSlice();
}

// The pinned BusyBox layer stores its applets as hard links to bin/[.
// Never follow links or materialize archive paths on the host.
const LinuxBinary = enum {
    busybox,
    musl,
    alpine_busybox,

    fn destination(self: LinuxBinary) []const u8 {
        return switch (self) {
            .busybox => "bin/busybox",
            .musl => interpreter,
            .alpine_busybox => "usr/bin/busybox",
        };
    }

    fn read(self: LinuxBinary, allocator: mem.Allocator, reader: *Io.Reader) ![]u8 {
        const expected: []const u8 = switch (arch) {
            .x86_64 => switch (self) {
                .busybox => "a8f8e4d190ee9a769d8e9487c3fd4b7031c7f3c3163bd20ab8a86d309c0a28eb",
                .musl => "095b047c631447e4fa50401fa7ffce01f678587040d65ba18c574981dc630de5",
                .alpine_busybox => "01a989eb4d1d04b0d146c790ac536abd88f374ec74a2e110c58910b840d42045",
            },
            .aarch64 => switch (self) {
                .busybox => "4153c38e5fae82970d47f082bd2de92cc52339220a601290b415de70e3990db0",
                .musl => "53282acc2be8a08a9fdcf880334bf35bbfd0a13862b7f3616be3919fcda11793",
                .alpine_busybox => "97d52efa149563c8d886e3670e2496d4140d3c54138017afd3a105e0397fae2e",
            },
            .riscv64 => switch (self) {
                .busybox => "c681b88a60ca5c03620e2dd1bd25bcba3bb529c141f0bda8d5c6cf0b995e3198",
                .musl => "c9b88c0f6e5cf382bade9143c9f2638cbf44a88701b53475636509519761c2d7",
                .alpine_busybox => "245c92eb9c05fd07013325120c03a7f595f954e89729496d76aff95691d7ce97",
            },
        };
        var name: [256]u8 = undefined;
        var link: [256]u8 = undefined;
        var it = std.tar.Iterator.init(reader, .{ .file_name_buffer = &name, .link_name_buffer = &link });
        while (try it.next()) |file| {
            if (file.kind != .file) continue;
            if (self == .busybox and !mem.eql(u8, file.name, "bin/[")) return error.InvalidBusyBoxLayer;
            if (self == .musl and !mem.eql(u8, file.name, "./" ++ interpreter)) continue;
            if (self == .alpine_busybox and !mem.eql(u8, file.name, "./bin/busybox")) continue;
            if (file.size == 0 or file.size > 2 * 1024 * 1024) return error.InvalidBinarySize;
            const bytes = try allocator.alloc(u8, @intCast(file.size));
            errdefer allocator.free(bytes);
            try reader.readSliceAll(bytes);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            if (!mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), expected))
                return error.BinaryDigestMismatch;
            return bytes;
        }
        return error.MissingBinary;
    }
};

test "BusyBox import rejects other payloads and does not follow archive paths" {
    const t = std.testing;
    const archive = try buildArchive(t.allocator, &.{
        .{ .dir = "bin" },
        .{ .file = .{ .tar_path = "bin/[", .data = "wrong executable", .mode = 0o755 } },
    });
    defer t.allocator.free(archive);
    var reader = Io.Reader.fixed(archive);
    try t.expectError(error.BinaryDigestMismatch, LinuxBinary.busybox.read(t.allocator, &reader));
    const other = try buildArchive(t.allocator, &.{
        .{ .file = .{ .tar_path = "bin/other", .data = "another program", .mode = 0o755 } },
    });
    defer t.allocator.free(other);
    reader = .fixed(other);
    try t.expectError(error.InvalidBusyBoxLayer, LinuxBinary.busybox.read(t.allocator, &reader));
    reader = .fixed(&@as([1024]u8, @splat(0)));
    try t.expectError(error.MissingBinary, LinuxBinary.busybox.read(t.allocator, &reader));
}

test "musl import checks the selected regular file and ignores path lookalikes" {
    const t = std.testing;
    const archive = try buildArchive(t.allocator, &.{
        .{ .file = .{ .tar_path = "tmp/../" ++ interpreter, .data = "fake", .mode = 0o755 } },
        .{ .file = .{ .tar_path = "./" ++ interpreter, .data = "wrong", .mode = 0o755 } },
    });
    defer t.allocator.free(archive);
    var reader = Io.Reader.fixed(archive[0..1024]);
    try t.expectError(error.MissingBinary, LinuxBinary.musl.read(t.allocator, &reader));
    reader = .fixed(archive);
    try t.expectError(error.BinaryDigestMismatch, LinuxBinary.musl.read(t.allocator, &reader));
}

fn stripLeadingSlash(path: []const u8) []const u8 {
    var s = path;
    while (s.len > 0 and s[0] == '/') {
        s = s[1..];
    }
    return s;
}

test "mktar builds valid USTAR archive readable by freestanding std.tar.Iterator" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const motd = "Welcome to Cater!\n";
    const archive = try buildArchive(alloc, &.{
        .{ .dir = "etc" },
        .{ .dir = "bin" },
        .{ .file = .{ .tar_path = "etc/motd", .data = motd, .mode = 0o644 } },
        .{ .file = .{ .tar_path = "bin/hello", .data = "\x7fELF-demo", .mode = 0o755 } },
    });
    defer alloc.free(archive);

    var fixed_reader: Io.Reader = .fixed(archive);
    var name_buf: [256]u8 = undefined;
    var link_buf: [256]u8 = undefined;
    var it: std.tar.Iterator = .init(&fixed_reader, .{
        .file_name_buffer = &name_buf,
        .link_name_buffer = &link_buf,
    });

    var found_motd = false;
    var found_hello = false;
    var dir_count: usize = 0;

    while (try it.next()) |entry| {
        if (entry.kind == .directory) {
            dir_count += 1;
        } else if (entry.kind == .file) {
            const offset = fixed_reader.seek;
            const slice = archive[offset .. offset + @as(usize, @intCast(entry.size))];
            if (mem.eql(u8, entry.name, "etc/motd")) {
                try testing.expectEqualStrings(motd, slice);
                found_motd = true;
            } else if (mem.eql(u8, entry.name, "bin/hello")) {
                try testing.expectEqualStrings("\x7fELF-demo", slice);
                found_hello = true;
            }
        }
    }

    try testing.expectEqual(@as(usize, 2), dir_count);
    try testing.expect(found_motd);
    try testing.expect(found_hello);
}
