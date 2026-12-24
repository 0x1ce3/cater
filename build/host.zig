//! Host executables and filesystem operations.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const deps = @import("dependencies.zig");
const artifacts = @import("../tools/maintenance/artifacts.zig");

/// Tools consumed by image, launch and test steps.
pub const Tools = struct {
    mkimage: *std.Build.Step.Compile,
    mktar: *std.Build.Step.Compile,
    runner: *std.Build.Step.Compile,
    checker: *std.Build.Step.Compile,
    disk: *std.Build.Module,
};

/// Expose just the codecs and the block contract to offline tools.
pub fn diskFormats(b: *std.Build, abi_mod: *std.Build.Module, optimize: std.lang.Optimize) *std.Build.Module {
    const formats = b.createModule(.{
        .root_source_file = b.path("kernel/disk_formats.zig"),
        .target = b.graph.host,
        .optimize = optimize,
    });
    formats.addImport("cater_abi", abi_mod);
    return formats;
}

/// Register host-only commands and their native libraries.
pub fn register(b: *std.Build, guest_mod: *std.Build.Module, abi_mod: *std.Build.Module, ext4: bool) Tools {
    const host_target = b.graph.host;
    const console = b.addExecutable(.{
        .name = artifacts.console.name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(artifacts.console.source),
            .target = host_target,
            .optimize = .safe,
        }),
    });
    const connect = b.addRunArtifact(console);
    connect.addPassthruArgs();
    connect.stdio = .inherit;
    b.step("console", "Open a serial terminal (-- PORT [BAUD])").dependOn(&connect.step);
    b.step("console-bin", "Install the standalone Cater serial terminal").dependOn(&b.addInstallArtifact(console, .{}).step);

    // The image builders and launcher share the filesystem libraries with the guest.
    const mkimage_exe = b.addExecutable(.{
        .name = "mkimage",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/image/mkimage.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    const mktar_exe = b.addExecutable(.{
        .name = "mktar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/image/mktar.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    mktar_exe.root_module.addImport("guest", guest_mod);

    const formats = diskFormats(b, abi_mod, .safe);
    const ext_image = b.createModule(.{
        .root_source_file = b.path("tools/disk/ext.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    ext_image.addImport("disk_formats", formats);
    deps.addLwext4(b, ext_image, &.{}, ext4);
    const ext_check = b.addExecutable(.{ .name = "extcheck", .root_module = ext_image });
    b.installArtifact(ext_check);
    const ext_run = b.addRunArtifact(ext_check);
    ext_run.addPassthruArgs();
    ext_run.has_side_effects = true;
    b.step("extcheck", "Inspect an ext volume or use --create [ext2|ext3|ext4] NEW, --protect SOURCE NEW or --export SOURCE NEW").dependOn(&ext_run.step);

    const disk_tools = b.createModule(.{
        .root_source_file = b.path("tools/disk/mod.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    disk_tools.addImport("disk_formats", formats);
    deps.addFatFs(b, disk_tools, &.{});
    mkimage_exe.root_module.addImport("disk_tools", disk_tools);
    const checker = b.addExecutable(.{
        .name = "fatcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/disk/fatcheck.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });
    checker.root_module.addImport("disk_tools", disk_tools);
    b.installArtifact(checker);
    const check_disk = b.addRunArtifact(checker);
    check_disk.addPassthruArgs();
    check_disk.has_side_effects = true;
    b.step("fatcheck", "Inspect an offline Cater data image without modifying it").dependOn(&check_disk.step);

    const prune = b.addRunArtifact(b.addExecutable(.{
        .name = "prune",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/maintenance/prune.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    }));
    prune.addPassthruArgs();
    prune.has_side_effects = true;
    b.step("prune", "Remove obsolete images, programs and debug files from .zig-cache/o").dependOn(&prune.step);

    const qemu_runner_exe = b.addExecutable(.{
        .name = "qemu-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/qemu/runner.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    const profile = b.addOptions();
    profile.addOption(bool, "ntfs", ext4);
    qemu_runner_exe.root_module.addOptions("profile", profile);
    deps.addLwext4(b, qemu_runner_exe.root_module, &.{}, ext4);
    qemu_runner_exe.root_module.addImport("guest", guest_mod);
    qemu_runner_exe.root_module.addImport("disk_tools", disk_tools);

    return .{ .mkimage = mkimage_exe, .mktar = mktar_exe, .runner = qemu_runner_exe, .checker = checker, .disk = disk_tools };
}
