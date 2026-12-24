//! Cater build entry point. Each invocation owns an independent build graph.

const std = @import("std");
const targets = @import("build/targets.zig");
const Arch = targets.Arch;
const initrd = @import("build/initrd.zig");
const images = @import("build/images.zig");
const Clock = @import("tools/qemu/suite_report.zig").Clock;

/// Register the kernel, userland, host tools and verification steps.
pub fn build(b: *std.Build) void {
    const arch = b.option(Arch, "arch", "Target CPU architecture (default: riscv64)") orelse .riscv64;
    const optimize = b.standardOptimizeOption(.{});
    const clock = b.option(Clock, "clock", "Bootstrap time from the RTC, firmware only or uptime only") orelse .auto;
    const ktest = b.option(bool, "ktest", "Enable in-kernel QEMU integration self-test suite") orelse false;
    const ext4 = b.option(bool, "ext4", "Include GPL modules for ext4 and NTFS") orelse true;
    const guest = b.addOptions();
    guest.addOption(Arch, "arch", arch);
    const guest_mod = guest.createModule();

    const abi_mod = b.createModule(.{
        .root_source_file = b.path("abi/mod.zig"),
    });
    abi_mod.addImport("guest", guest_mod);

    @import("build/distribution.zig").installDistribution(b, arch, optimize, ext4);
    const host = @import("build/host.zig").register(b, guest_mod, abi_mod, ext4);
    @import("build/tests.zig").register(b, guest_mod, abi_mod, host.checker, host.disk, ext4);
    const user_target = targets.resolveUserTarget(b, arch);
    const symbols = b.option([]const u8, "user-symbols", "Keep debug information for a named Cater app in the initrd");
    const probes = b.option(bool, "probes", "Include validation programs with normal PID 1") orelse false;
    const verification = ktest or probes or std.mem.eql(u8, symbols orelse "", "utest");
    const test_tar = initrd.buildInitrd(b, host.mktar, user_target, abi_mod, arch, optimize, .verification, symbols) orelse return;
    const initrd_tar = if (verification) test_tar else initrd.buildInitrd(b, host.mktar, user_target, abi_mod, arch, optimize, .system, symbols) orelse return;
    const install_initrd = b.addInstallFile(initrd_tar, "img/initrd.tar");
    b.getInstallStep().dependOn(&install_initrd.step);
    b.step("initrd", "Install only the selected guest userland").dependOn(&install_initrd.step);

    const config: images.Config = .{
        .mkimage = host.mkimage,
        .abi = abi_mod,
        .guest = guest_mod,
        .arch = arch,
        .optimize = optimize,
        .clock = clock,
        .ext4 = ext4,
    };
    const normal_img = config.make(b, initrd_tar, if (ktest) .selftest else .normal);
    const install_img = b.addInstallFile(normal_img.disk_img, b.fmt("img/{s}", .{arch.image(b, false)}));
    b.getInstallStep().dependOn(&install_img.step);
    b.installArtifact(normal_img.kernel_exe);

    @import("build/qemu.zig").register(b, host.runner, config, normal_img, test_tar, ktest, verification);
}
