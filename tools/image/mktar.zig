//! Pure-Zig deterministic USTAR Initrd archive builder (`tools/image/mktar.zig`).
//!
//! Packs directories, host files (such as cross-compiled U-mode ELF binaries),
//! and inline text assets into a reproducible POSIX USTAR `.tar` archive using
//! Zig 0.17.1's `std.tar.Writer` (`mtime = 0`), requiring zero external tools.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;

const arch = @import("guest").arch;
const gnu_loader = switch (arch) {
    .x86_64 => "ld-linux-x86-64.so.2",
    .aarch64 => "ld-linux-aarch64.so.1",
    .riscv64 => "ld-linux-riscv64-lp64d.so.1",
};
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
        } else if ((mem.eql(u8, arg, "--busybox") or mem.eql(u8, arg, "--alpine") or mem.eql(u8, arg, "--glibc")) and idx + 1 < args.len) {
            const binaries: []const LinuxBinary = if (mem.eql(u8, arg, "--busybox"))
                &.{.busybox}
            else if (mem.eql(u8, arg, "--glibc"))
                &.{ .loader, .libc, .libm, .resolv, .libpthread, .getconf, .gnu_busybox }
            else
                &.{ .musl, .alpine_busybox };
            idx += 1;
            const layer = try cwd.readFileAlloc(io, args[idx], arena, read_limit);
            var source = Io.Reader.fixed(layer);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var gzip = std.compress.flate.Decompress.init(&source, .gzip, &window);
            try readLayer(arena, &gzip.reader, binaries, &entries);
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
            "usage: mktar --out <initrd.tar> [--dir <path>] [--file <tar>=<host>] [--inline <tar>=<text>] [--busybox <rootfs.tar.gz>] [--alpine <rootfs.tar.gz>] [--glibc <rootfs.tar.gz>]\n",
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
    gnu_busybox,
    getconf,
    loader,
    libc,
    libm,
    resolv,
    libpthread,

    fn source(self: LinuxBinary) []const u8 {
        return switch (self) {
            .busybox, .gnu_busybox => "bin/[",
            .musl => "./" ++ interpreter,
            .alpine_busybox => "./bin/busybox",
            .getconf => "bin/getconf",
            .loader => "lib/" ++ gnu_loader,
            .libc => "lib/libc.so.6",
            .libm => "lib/libm.so.6",
            .resolv => "lib/libresolv.so.2",
            .libpthread => "lib/libpthread.so.0",
        };
    }

    fn destination(self: LinuxBinary) []const u8 {
        return switch (self) {
            .busybox => "bin/busybox",
            .musl => interpreter,
            .alpine_busybox => "usr/bin/busybox",
            .gnu_busybox => "usr/gnu/busybox",
            .loader => if (arch == .x86_64) "lib64/" ++ gnu_loader else self.source(),
            else => self.source(),
        };
    }

    fn digest(self: LinuxBinary) []const u8 {
        return switch (arch) {
            .x86_64 => switch (self) {
                .gnu_busybox => "786295804cdc6f04ce18325a96b2a7bf17ecc29d89fbb76d23b6f46370deb451",
                .getconf => "26351dd8e1ff13afc65141fcacb652c9d6df52a1d2bb667c6c345c51c4af69dc",
                .loader => "b2df024c2ba0a5885e975534a53531a4af5294a1427deb5518ceea2280e8fdd5",
                .libc => "c66a84daaeb6dc9e981282f22685037ba36914860f749c45dff6ab4273f4ffde",
                .libm => "6d567d53e895273ca14a1f9dc164fc6c8d39aed2f60aa46a733c2784228915f3",
                .resolv => "4e4dacbfc4a346b8ec1ac2a5ebed3899a00352824a3b6a703ff695053c7c1078",
                .libpthread => "85e21f7dba0394411d00959176fd18b470e575b0b05f1f4f41e5636802ce0500",
                .busybox => "a8f8e4d190ee9a769d8e9487c3fd4b7031c7f3c3163bd20ab8a86d309c0a28eb",
                .musl => "095b047c631447e4fa50401fa7ffce01f678587040d65ba18c574981dc630de5",
                .alpine_busybox => "01a989eb4d1d04b0d146c790ac536abd88f374ec74a2e110c58910b840d42045",
            },
            .aarch64 => switch (self) {
                .gnu_busybox => "f19470457088612bc3285404783d9f93533d917e869050aca13a4139b937c0a5",
                .getconf => "5e23af85fed8430d1e39cd14b4745d9edcc60b912e7755a6ea562aba7b182d86",
                .loader => "e2fa552fc16cd677a7a2642944da3c00f8e53613d49d39ae6274c2e551d0fade",
                .libc => "fc40e38df5df54fccfaa4fc3040dba6e299721a3d3e7b1024da8ae0ccd584170",
                .libm => "a8afb2d1f4a0c5e14c0fc82f794ec839eafe29738907aa92895410f57630bbe2",
                .resolv => "32350d33eecae756cbc154555f329e908c4552c642c650d9720cd6edb29d3d66",
                .libpthread => "b4f0bcbb029e42861545757592356a490d87ef42cfa8a7f2d4295846e42698b5",
                .busybox => "4153c38e5fae82970d47f082bd2de92cc52339220a601290b415de70e3990db0",
                .musl => "53282acc2be8a08a9fdcf880334bf35bbfd0a13862b7f3616be3919fcda11793",
                .alpine_busybox => "97d52efa149563c8d886e3670e2496d4140d3c54138017afd3a105e0397fae2e",
            },
            .riscv64 => switch (self) {
                .gnu_busybox => "845bea023febdfe4e7fa050a507d0ea4be014700ca37523214b130625f0432b4",
                .getconf => "ba45c2a47ce9b949a7e100f0738c2be4cc227a2e9caebb180c064b4a41194182",
                .loader => "63f1c12649b9ca8f3a33fa6e68d02a836231746c1b56759affcb7308946851bd",
                .libc => "c71e057387780a5c73262fa631945359082a536c28b0446f4171a59724af12d3",
                .libm => "b5bffb00f3561c9455a4896b318e7ad2d311a1b0064a4fd6ef492d021215763f",
                .resolv => "c41633b21589eb630bee0ddff6530e96c3adbe84378ae85be49c66513d0e8e25",
                .libpthread => "8bd08a0884cefc2ab52748f9467687814ecf1725aa5835a1bd7ae2e87d8c6a8c",
                .busybox => "c681b88a60ca5c03620e2dd1bd25bcba3bb529c141f0bda8d5c6cf0b995e3198",
                .musl => "c9b88c0f6e5cf382bade9143c9f2638cbf44a88701b53475636509519761c2d7",
                .alpine_busybox => "245c92eb9c05fd07013325120c03a7f595f954e89729496d76aff95691d7ce97",
            },
        };
    }

    fn read(self: LinuxBinary, allocator: mem.Allocator, reader: *Io.Reader) ![]const u8 {
        var entries: std.ArrayList(TarEntrySpec) = .empty;
        defer entries.deinit(allocator);
        try readLayer(allocator, reader, &.{self}, &entries);
        return entries.items[0].file.data;
    }
};

// Stream every pinned layer once, selecting only exact regular file names.
// BusyBox hard links are applet aliases. Never follow their targets.
fn readLayer(allocator: mem.Allocator, reader: *Io.Reader, binaries: []const LinuxBinary, entries: *std.ArrayList(TarEntrySpec)) !void {
    const start = entries.items.len;
    errdefer {
        for (entries.items[start..]) |entry| allocator.free(entry.file.data);
        entries.items.len = start;
    }
    var seen: [@typeInfo(LinuxBinary).@"enum".field_names.len]bool = @splat(false);
    var name: [256]u8 = undefined;
    var link: [256]u8 = undefined;
    var diagnostics = std.tar.Diagnostics{ .allocator = allocator };
    defer diagnostics.deinit();
    var checked: usize = 0;
    var it = std.tar.Iterator.init(reader, .{ .file_name_buffer = &name, .link_name_buffer = &link, .diagnostics = &diagnostics });
    while (try it.next()) |file| {
        for (diagnostics.errors.items[checked..]) |issue| {
            if (issue != .unsupported_file_type or issue.unsupported_file_type.file_type != .hard_link)
                return error.TarUnsupportedHeader;
        }
        checked = diagnostics.errors.items.len;
        if (file.kind != .file) continue;
        for (binaries) |binary| {
            if (!mem.eql(u8, file.name, binary.source())) {
                if (binary == .busybox) return error.InvalidBusyBoxLayer;
                continue;
            }
            const key = @backingInt(binary);
            if (seen[key]) return error.DuplicateBinary;
            seen[key] = true;
            if (file.size == 0 or file.size > 2 * 1024 * 1024) return error.InvalidBinarySize;
            const bytes = try allocator.alloc(u8, @intCast(file.size));
            errdefer allocator.free(bytes);
            var output = Io.Writer.fixed(bytes);
            try it.streamRemaining(file, &output);
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            if (!mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), binary.digest()))
                return error.BinaryDigestMismatch;
            try entries.append(allocator, .{ .file = .{
                .tar_path = binary.destination(),
                .data = bytes,
                .mode = 0o755,
            } });
            if (entries.items.len - start == binaries.len) return;
            break;
        }
    }
    return error.MissingBinary;
}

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

test "GNU layers require exact regular files with matching digests" {
    const t = std.testing;
    const archive = try buildArchive(t.allocator, &.{
        .{ .file = .{ .tar_path = "lib/../lib/libc.so.6", .data = "fake", .mode = 0o755 } },
        .{ .file = .{ .tar_path = "lib/libc.so.6", .data = "wrong", .mode = 0o755 } },
    });
    defer t.allocator.free(archive);
    var reader = Io.Reader.fixed(archive[0..1024]);
    try t.expectError(error.MissingBinary, LinuxBinary.libc.read(t.allocator, &reader));
    reader = .fixed(archive);
    try t.expectError(error.BinaryDigestMismatch, LinuxBinary.libc.read(t.allocator, &reader));
}
