//! Guest archive manifest, Linux runtime and default configuration.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const Arch = @import("targets.zig").Arch;

const userspace = @import("userspace.zig");

/// Only verification boots carry user suites and their C helpers.
pub const Payload = enum { system, verification, native };

/// Build a reproducible boot archive with the selected guest binaries.
pub fn buildInitrd(
    b: *std.Build,
    mktar_exe: *std.Build.Step.Compile,
    user_target: std.Build.ResolvedTarget,
    abi_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    payload: Payload,
    symbols: ?[]const u8,
) ?std.Build.LazyPath {
    const run_mktar = b.addRunArtifact(mktar_exe);
    run_mktar.addArgs(&.{
        "--dir", "bin",
        "--dir", "lib",
        "--dir", "usr",
        "--dir", "usr/bin",
        "--dir", "etc",
        "--dir", "tmp",
        "--dir", "dev",
        "--dir", "proc",
        "--dir", "data",
        "--dir", "media",
    });
    inline for (.{ "hosts", "motd", "os-release" }) |file| {
        run_mktar.addArg("--file");
        run_mktar.addPrefixedFileArg("etc/" ++ file ++ "=", b.path("config/rootfs/etc/" ++ file));
    }

    userspace.addApps(b, run_mktar, user_target, abi_mod, arch, optimize, payload == .verification, symbols);
    if (payload == .verification) userspace.addProbes(b, run_mktar, user_target);
    if (payload != .native) addLinuxRuntime(b, run_mktar, arch) orelse return null;
    run_mktar.addArg("--out");
    return run_mktar.addOutputFileArg("initrd.tar");
}

fn addLinuxRuntime(b: *std.Build, run_mktar: *std.Build.Step.Run, arch: Arch) ?void {
    const alpine = b.dependency("alpine", .{});
    run_mktar.addArg("--alpine");
    run_mktar.addFileArg(alpine.path(b.fmt("{s}/alpine-minirootfs-3.24.4-{s}.tar.gz", .{ @tagName(arch), @tagName(arch) })));
    run_mktar.addArg("--file");
    run_mktar.addPrefixedFileArg("etc/musl-COPYRIGHT=", b.graph.path(.zig_lib, "libc/musl/COPYRIGHT"));

    const busybox = switch (arch) {
        .x86_64 => b.lazyDependency("busybox_x86_64", .{}) orelse return null,
        .riscv64 => b.dependency("busybox", .{}),
        .aarch64 => b.lazyDependency("busybox_aarch64", .{}) orelse return null,
    };
    const platform = switch (arch) {
        .riscv64 => "riscv64",
        .aarch64 => "arm64v8",
        .x86_64 => "amd64",
    };
    run_mktar.addArgs(&.{ "--dir", "usr/gnu" });
    if (arch == .x86_64) run_mktar.addArgs(&.{ "--dir", "lib64" });
    run_mktar.addArg("--busybox");
    run_mktar.addFileArg(busybox.path(b.fmt("latest-1/musl/{s}/rootfs.tar.gz", .{platform})));
    run_mktar.addArg("--glibc");
    run_mktar.addFileArg(busybox.path(b.fmt("latest-1/glibc/{s}/rootfs.tar.gz", .{platform})));
    return {};
}
