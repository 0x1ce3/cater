//! Root Zig build script for the Cater hybrid operating system kernel.
//!
//! Coordinates multi-architecture kernel compilation, pinned third-party C/EFI
//! dependencies (`limine`, `flanterm`, `dtc/libfdt`), pure-Zig UEFI disk image
//! generation, host unit tests, formatting checks, and QEMU execution.

const std = @import("std");

/// Supported target architectures for Cater.
pub const Arch = enum {
    riscv64,
};

pub fn build(b: *std.Build) void {
    const arch = b.option(Arch, "arch", "Target CPU architecture (default: riscv64)") orelse .riscv64;
    _ = arch;
    const optimize = b.standardOptimizeOption(.{});
    _ = optimize;

    const host_target = b.graph.host;

    // Host build tools (pure Zig, zero external dependencies).
    const mkimage_mod = b.createModule(.{
        .root_source_file = b.path("tools/mkimage.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    const mkimage_exe = b.addExecutable(.{
        .name = "mkimage",
        .root_module = mkimage_mod,
    });
    b.installArtifact(mkimage_exe);

    const qemu_runner_mod = b.createModule(.{
        .root_source_file = b.path("tools/qemu_runner.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    const qemu_runner_exe = b.addExecutable(.{
        .name = "qemu-runner",
        .root_module = qemu_runner_mod,
    });
    b.installArtifact(qemu_runner_exe);

    // Host-side unit tests covering pure libraries and build tools.
    const test_step = b.step("test", "Run host-side unit tests");

    const mkimage_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkimage.zig"),
            .target = host_target,
            .optimize = .Debug,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(mkimage_tests).step);

    const lib_test_files = [_][]const u8{
        "src/lib/align.zig",
        "src/lib/bitmap.zig",
        "src/lib/ring_buffer.zig",
    };
    for (lib_test_files) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = host_target,
                .optimize = .debug,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Code formatting steps.
    const fmt_paths = [_]std.Build.LazyPath{
        b.path("build.zig"),
        b.path("src"),
        b.path("tools"),
    };

    const fmt_step = b.step("fmt", "Format all Zig source files in place");
    const fmt_cmd = b.addFmt(.{ .paths = &fmt_paths });
    fmt_step.dependOn(&fmt_cmd.step);

    const fmt_check_step = b.step("fmt-check", "Verify all Zig source files match zig fmt");
    const fmt_check_cmd = b.addFmt(.{ .paths = &fmt_paths, .check = true });
    fmt_check_step.dependOn(&fmt_check_cmd.step);

    // Git pre-commit hook installation helper.
    const setup_hooks_step = b.step("setup-hooks", "Configure Git core.hooksPath to scripts/git-hooks");
    const git_hook_cmd = b.addSystemCommand(&.{ "git", "config", "core.hooksPath", "scripts/git-hooks" });
    setup_hooks_step.dependOn(&git_hook_cmd.step);
}
