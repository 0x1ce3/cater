//! Source and notice installation for both dependency profiles.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const Arch = @import("targets.zig").Arch;

/// Register source and license steps for the selected profile.
pub fn installDistribution(b: *std.Build, arch: Arch, optimize: std.lang.Optimize, ext4: bool) void {
    const profile = if (ext4) "ext4" else "lean";
    const sources = b.step("sources", "Collect Cater sources, licenses and pinned C dependencies");
    const notes = b.step("licenses", "Install notices for the selected kernel and host tools");
    b.getInstallStep().dependOn(notes);
    sources.dependOn(notes);
    const pins = b.dependency("lwext4", .{});
    const label = b.fmt("share/cater/{s}", .{profile});
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = @embedFile("../build.zig.zon"),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch @panic("cannot read Cater package version");
    const recipe = b.addWriteFiles().add("BUILD.txt", b.fmt("Cater package {s}\nZig {s}\nzig build -j1 -Darch={s} -Doptimize={s} -Dext4={}\nSee DISTRIBUTION.md and the pinned versions in build.zig.zon.\n", .{ manifest.version, @import("builtin").zig_version_string, @tagName(arch), @tagName(optimize), ext4 }));
    notes.dependOn(&b.addInstallFile(recipe, b.pathJoin(&.{ label, "BUILD.txt" })).step);
    inline for (.{ "LICENSE", "DISTRIBUTION.md" }) |name| {
        notes.dependOn(&b.addInstallFile(b.path(name), b.pathJoin(&.{ label, name })).step);
    }
    // Preserve every third-party header and file-specific notice, including
    // the additional attribution in ext4_hash.c. Never strip upstream headers.
    inline for (.{ "src", "include" }) |dir| {
        notes.dependOn(&b.addInstallDirectory(.{
            .source_dir = pins.path(dir),
            .install_dir = .prefix,
            .install_subdir = b.pathJoin(&.{ label, "lwext4", dir }),
            .include_extensions = &.{ ".c", ".h" },
            .exclude_extensions = if (ext4) &.{} else &.{ "ext4_extent.c", "ext4_xattr.c" },
        }).step);
    }
    inline for (.{ .{ "fatfs", "ff.c" }, .{ "fatfs", "option/ffunicode.c" }, .{ "lwext4", "LICENSE" }, .{ "lwext4", "README.md" }, .{ "flanterm", "LICENSE" }, .{ "dtc", "BSD-2-Clause" }, .{ "dtc", "README.license" } }) |pair| {
        notes.dependOn(&b.addInstallFile(b.dependency(pair[0], .{}).path(pair[1]), b.pathJoin(&.{ label, pair[0], pair[1] })).step);
    }
    inline for (.{ .{ "fatfs", "include" }, .{ "flanterm", "src" }, .{ "dtc", "libfdt" } }) |pair| {
        notes.dependOn(&b.addInstallDirectory(.{
            .source_dir = b.dependency(pair[0], .{}).path(pair[1]),
            .install_dir = .prefix,
            .install_subdir = b.pathJoin(&.{ label, pair[0], pair[1] }),
            .include_extensions = &.{ ".c", ".h" },
        }).step);
    }
    inline for (.{ "lib9660", "ntfs3g" }) |package| {
        if (ext4 or comptime std.mem.eql(u8, package, "lib9660")) {
            notes.dependOn(&b.addInstallDirectory(.{
                .source_dir = b.dependency(package, .{}).path(""),
                .install_dir = .prefix,
                .install_subdir = b.pathJoin(&.{ label, package }),
            }).step);
        }
    }
    inline for (.{ "build.zig", "build.zig.zon", "LICENSE", "DISTRIBUTION.md", "README.md" }) |path| {
        sources.dependOn(&b.addInstallFile(b.path(path), b.pathJoin(&.{ "source", path })).step);
    }
    inline for (.{ "build", "boards", "abi", "kernel", "tools", "userspace", "config" }) |dir| {
        sources.dependOn(&b.addInstallDirectory(.{
            .source_dir = b.path(dir),
            .install_dir = .prefix,
            .install_subdir = b.pathJoin(&.{ "source", dir }),
            .exclude_extensions = &.{".pyc"},
        }).step);
    }
}
