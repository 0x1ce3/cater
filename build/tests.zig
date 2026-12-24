//! Host suites, formatting and repository checks.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const deps = @import("dependencies.zig");

const artifacts = @import("../tools/maintenance/artifacts.zig");

/// Register checks without booting the guest.
pub fn register(b: *std.Build, guest_mod: *std.Build.Module, abi_mod: *std.Build.Module, checker: *std.Build.Step.Compile, disk_tools: *std.Build.Module, ext4: bool) void {
    const host_target = b.graph.host;
    // Host-side unit tests covering pure libraries, memory algorithms, handles, and build tools.
    const test_step = b.step("test", "Run host-side unit tests");
    // Exercise the installed command's JSON and error-exit path in host CI.
    const malformed = b.addWriteFiles().add("partial.img", "incomplete");
    const check_partial = b.addRunArtifact(checker);
    check_partial.addArg("--json");
    check_partial.addFileArg(malformed);
    check_partial.expectExitCode(2);
    check_partial.expectStdErrEqual("");
    test_step.dependOn(&check_partial.step);
    for (artifacts.host_tests) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = host_target,
                .optimize = .debug,
            }),
        });
        if (std.mem.eql(u8, path, "userspace/host_tests.zig")) {
            const sdk = b.createModule(.{ .root_source_file = b.path("userspace/sdk/cater.zig") });
            sdk.addImport("cater_abi", abi_mod);
            t.root_module.addImport("cater", sdk);
        }
        if (std.mem.eql(u8, path, "kernel/host_tests.zig")) {
            deps.addLwext4(b, t.root_module, &.{}, ext4);
            deps.addFatFs(b, t.root_module, &.{});
            deps.addMedia(b, t.root_module, &.{}, ext4);
        }
        if (std.mem.eql(u8, path, "tools/disk/host_tests.zig")) {
            t.root_module.addImport("disk_formats", @import("host.zig").diskFormats(b, abi_mod, .debug));
            deps.addFatFs(b, t.root_module, &.{});
            deps.addLwext4(b, t.root_module, &.{}, ext4);
        }
        if (std.mem.eql(u8, path, "tools/host_tests.zig")) t.root_module.addImport("disk_tools", disk_tools);
        t.root_module.addImport("guest", guest_mod);
        if (std.mem.startsWith(u8, path, "userspace/") or std.mem.startsWith(u8, path, "kernel/")) t.root_module.addImport("cater_abi", abi_mod);
        const tests = b.addRunArtifact(t);
        if (std.mem.eql(u8, path, "tools/checks/layers.zig")) {
            // The import check reads source trees outside its build graph.
            tests.setCwd(b.path("."));
            tests.has_side_effects = true;
        }
        test_step.dependOn(&tests.step);
    }

    // Code formatting steps.
    const fmt_paths = [_]std.Build.LazyPath{
        b.path("build.zig"), b.path("build"),
        b.path("abi"),       b.path("kernel"),
        b.path("tools"),     b.path("userspace"),
    };

    const fmt_step = b.step("fmt", "Format all Zig source files in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = &fmt_paths }).step);

    const fmt_check_step = b.step("fmt-check", "Verify all Zig source files match zig fmt");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = &fmt_paths, .check = true }).step);

    // Git pre-commit hook installation helper.
    const setup_hooks_step = b.step("setup-hooks", "Configure Git core.hooksPath to scripts/git-hooks");
    setup_hooks_step.dependOn(&b.addSystemCommand(&.{ "git", "config", "core.hooksPath", "scripts/git-hooks" }).step);
}
