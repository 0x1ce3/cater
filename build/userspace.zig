//! Build native programs and Linux compatibility probes.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const Arch = @import("targets.zig").Arch;

const artifacts = @import("../tools/artifacts.zig");

/// Cross-compile applications against one SDK and ABI instance.
pub fn addApps(
    b: *std.Build,
    run_mktar: *std.Build.Step.Run,
    user_target: std.Build.ResolvedTarget,
    abi_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    verification: bool,
    symbols: ?[]const u8,
) void {
    const user_sdk_mod = b.createModule(.{
        .root_source_file = b.path("user/lib/cater.zig"),
        .target = user_target,
        .optimize = optimize,
        .code_model = if (arch == .riscv64) .medany else .small,
        .omit_frame_pointer = false,
        .red_zone = false,
        .pic = false,
        .link_libc = false,
        .stack_protector = false,
        .stack_check = false,
    });
    user_sdk_mod.addImport("cater_abi", abi_mod);

    // DWARF for every executable would fill the boot partition even when
    // the loadable segments fit easily. Leave one program intact on request.
    var matched = false;
    for (artifacts.user_apps) |app_name| {
        if (!verification and std.mem.eql(u8, app_name, "utest")) continue;
        const keep_symbols = if (symbols) |name| std.mem.eql(u8, name, app_name) else false;
        matched = matched or keep_symbols;
        const app_mod = b.createModule(.{
            .root_source_file = b.path(if (std.mem.eql(u8, app_name, "utest")) "user/tests/utest.zig" else b.fmt("user/apps/{s}.zig", .{app_name})),
            .target = user_target,
            .optimize = optimize,
            .code_model = if (arch == .riscv64) .medany else .small,
            .omit_frame_pointer = false,
            .red_zone = false,
            .pic = false,
            .link_libc = false,
            .stack_protector = false,
            .stack_check = false,
        });
        app_mod.addImport("cater", user_sdk_mod);
        app_mod.addImport("cater_abi", abi_mod);

        const entry_mod = b.createModule(.{
            .root_source_file = b.path("user/lib/entry.zig"),
            .strip = !keep_symbols,
            .target = user_target,
            .optimize = optimize,
            .code_model = if (arch == .riscv64) .medany else .small,
            .omit_frame_pointer = false,
            .red_zone = false,
            .pic = false,
            .link_libc = false,
            .stack_protector = false,
            .stack_check = false,
        });
        entry_mod.addImport("cater", user_sdk_mod);
        entry_mod.addImport("app", app_mod);
        entry_mod.addAssemblyFile(b.path(b.fmt("user/lib/crt0_{s}.S", .{@tagName(arch)})));

        const app_exe = b.addExecutable(.{
            .name = app_name,
            .root_module = entry_mod,
            .use_llvm = if (arch == .x86_64) true else null,
        });
        app_exe.setLinkerScript(b.path("user/linker.ld"));
        app_exe.bundle_compiler_rt = true;
        app_exe.entry = .{ .symbol_name = "_start" };

        run_mktar.addArg("--file");
        run_mktar.addPrefixedArtifactArg(b.fmt("bin/{s}=", .{app_name}), app_exe);
    }

    if (symbols != null and !matched) {
        const failure = b.addFail(b.fmt("unknown Cater app '{s}' for -Duser-symbols", .{symbols.?}));
        run_mktar.step.dependOn(&failure.step);
    }
}

/// Compile the static and dynamically linked Linux probes.
pub fn addProbes(b: *std.Build, run_mktar: *std.Build.Step.Run, user_target: std.Build.ResolvedTarget) void {
    // These programs are Linux ABI clients independent of Cater's SDK.
    const linux = b.resolveTargetQuery(.{ .cpu_arch = user_target.result.cpu.arch, .os_tag = .linux, .abi = .musl });
    const warnings: []const []const u8 = &.{ "-Wall", "-Wextra", "-Werror" };
    const probe = b.addExecutable(.{
        .name = "musl-test",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = linux,
            .optimize = .small,
            .link_libc = true,
            .strip = true,
        }),
    });
    const shared_probes = [_][]const u8{
        "user/linux/ext_files.c",
        "user/linux/threads.c",
        "user/linux/futex.c",
        "user/linux/futex_vector.c",
        "user/linux/lifecycle.c",
        "user/linux/udp_controls.c",
        "user/linux/local.c",
        "user/linux/named.c",
        "user/linux/events.c",
        "user/linux/signal_files.c",
        "user/linux/processes.c",
        "user/linux/terminal.c",
        "user/linux/usage.c",
        "user/linux/launch.c",
        "user/linux/timers.c",
        "user/linux/limits.c",
        "user/linux/memory.c",
        "user/linux/affinity.c",
        "user/linux/scheduling.c",
        "user/linux/pty.c",
        "user/linux/recording.c",
        "user/linux/procfs.c",
        "user/linux/monitor.c",
        "user/linux/clock.c",
        "user/linux/file_times.c",
        "user/linux/loopback.c",
        "user/linux/groups.c",
        "user/linux/ipv6.c",
        "user/linux/links.c",
        "user/linux/netlink.c",
        "user/linux/transfers.c",
        "user/linux/locks.c",
        "user/linux/notify.c",
        "user/linux/logs.c",
        "user/linux/probes.c",
    };
    probe.root_module.addCSourceFiles(.{ .files = &([_][]const u8{ "user/linux/musl_test.c", "user/linux/signals.c" } ++ shared_probes), .flags = warnings });
    run_mktar.addArg("--file");
    run_mktar.addPrefixedArtifactArg("bin/musl-test=", probe);

    const dynamic = b.addExecutable(.{
        .name = "dynamic-test",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .target = linux, .optimize = .small, .link_libc = true, .strip = true, .pic = true }),
    });
    dynamic.pie = true;
    dynamic.each_lib_rpath = false;
    dynamic.root_module.addCSourceFiles(.{ .files = &([_][]const u8{"user/linux/dynamic_test.c"} ++ shared_probes), .flags = warnings });
    for ([_][]const u8{ "counter", "plugin" }, 0..) |name, i| {
        const so = b.addLibrary(.{
            .name = name,
            .linkage = .dynamic,
            .root_module = b.createModule(.{ .target = linux, .optimize = .small, .link_libc = true, .strip = true, .pic = true }),
        });
        so.root_module.addCSourceFile(.{ .file = b.path(b.fmt("user/linux/{s}.c", .{name})), .flags = warnings });
        // Only the first library may appear in DT_NEEDED. The other tests dlopen.
        // linkLibrary would also embed the host build directory as a runpath.
        if (i == 0) dynamic.root_module.addObjectFile(so.getEmittedBin());
        run_mktar.addArg("--file");
        run_mktar.addPrefixedArtifactArg(b.fmt("lib/lib{s}.so=", .{name}), so);
    }
    run_mktar.addArg("--file");
    run_mktar.addPrefixedArtifactArg("bin/dynamic-test=", dynamic);
    const gnu = b.resolveTargetQuery(.{
        .cpu_arch = user_target.result.cpu.arch,
        .os_tag = .linux,
        .abi = .gnu,
        .glibc_version = .{ .major = 2, .minor = 36, .patch = 0 },
    });
    const glibc = b.addExecutable(.{
        .name = "glibc-test",
        .linkage = .dynamic,
        .root_module = b.createModule(.{ .target = gnu, .optimize = .small, .link_libc = true, .strip = true, .pic = true }),
    });
    glibc.pie = true;
    glibc.each_lib_rpath = false;
    glibc.root_module.addCSourceFiles(.{ .files = &.{ "user/linux/glibc_test.c", "user/linux/futex_vector.c" }, .flags = warnings });
    run_mktar.addArg("--file");
    run_mktar.addPrefixedArtifactArg("bin/glibc-test=", glibc);
}
