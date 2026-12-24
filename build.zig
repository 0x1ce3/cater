//! Root Zig build script for the Cater Kernel.
//!
//! Coordinates multi-architecture kernel compilation, pinned third-party C/EFI
//! dependencies (`limine`, `limine_protocol`, `flanterm`, `dtc/libfdt`),
//! pure-Zig UEFI disk image generation, host unit tests, formatting checks,
//! and QEMU execution.

const std = @import("std");
const artifacts = @import("tools/artifacts.zig");

/// Supported target architectures for Cater.
pub const Arch = enum {
    riscv64,
    aarch64,
    x86_64,

    fn efi(self: Arch) []const u8 {
        return switch (self) {
            .riscv64 => "BOOTRISCV64.EFI",
            .aarch64 => "BOOTAA64.EFI",
            .x86_64 => "BOOTX64.EFI",
        };
    }

    fn image(self: Arch, b: *std.Build, ktest: bool) []const u8 {
        return b.fmt("cater-{s}{s}.img", .{ @tagName(self), if (ktest) "-ktest" else "" });
    }
};

const Clock = @import("tools/suite_report.zig").Clock;
const BootMode = enum { normal, selftest, pci_assignment };

/// Register the kernel, userland, host tools and verification steps.
pub fn build(b: *std.Build) void {
    const arch = b.option(Arch, "arch", "Target CPU architecture (default: riscv64)") orelse .riscv64;
    const optimize = b.standardOptimizeOption(.{});
    const smp_count = b.option(u32, "smp", "Number of QEMU virtual CPUs (default: 4)") orelse 4;
    const qemu = b.option([]const u8, "qemu", "Override the QEMU executable used for run and test-qemu");
    const udp_port = b.option(u16, "udp-port", "Forward a host loopback UDP port to guest port 2223");
    const echo_port = b.option(u16, "echo-port", "Forward a host loopback TCP port to guest port 2222");
    const Mode = @import("tools/irq_mode.zig").Mode;
    const irq = b.option(Mode, "irq", "Interrupt controller (plic, aplic, imsic, gicv3 or ioapic)") orelse switch (arch) {
        .riscv64 => Mode.plic,
        .aarch64 => Mode.gicv3,
        .x86_64 => Mode.ioapic,
    };
    if ((irq == .gicv3) != (arch == .aarch64) or (irq == .ioapic) != (arch == .x86_64)) @panic("invalid interrupt controller for the selected CPU");
    const guests = b.option(u8, "imsic-guests", "Guest interrupt files per hart for -Dirq=imsic (0 to 7)") orelse 0;
    if (guests > 7 or (irq != .imsic and guests != 0)) @panic("invalid IMSIC guest file count");
    const msix = b.option(bool, "msix", "Expose MSI-X on PCI network and entropy devices") orelse true;
    const irq_options = [_][]const u8{ "--irq", @tagName(irq), "--imsic-guests", b.fmt("{d}", .{guests}), "--no-msix" };
    const irq_args = irq_options[0..if (msix) 4 else 5];
    const virtio_pci = b.option(bool, "virtio-pci", "Use modern PCI VirtIO devices instead of MMIO in QEMU") orelse (arch == .x86_64);
    if (arch == .x86_64 and !virtio_pci) @panic("Q35 requires PCI VirtIO");
    const net_links = b.option(u8, "net-links", "Ethernet adapters in the interactive guest (1 to 4)") orelse 1;
    if (net_links < 1 or net_links > 4) @panic("-Dnet-links must be in 1..4");
    const virtio_net = b.option(bool, "virtio-net", "Attach Ethernet for interactive runs") orelse true;
    const virtio_rng = b.option(bool, "virtio-rng", "Attach a VirtIO entropy source in QEMU") orelse true;
    const clock = b.option(Clock, "clock", "Bootstrap time from the RTC, firmware only or uptime only") orelse .auto;
    const ktest = b.option(bool, "ktest", "Enable in-kernel QEMU integration self-test suite") orelse false;
    const fw_code = b.option([]const u8, "fw-code", "Override path to EDK2 UEFI code firmware");
    const fw_vars = b.option([]const u8, "fw-vars", "Override path to EDK2 UEFI vars firmware");
    const fw_dir = b.option([]const u8, "fw-dir", "Limit EDK2 discovery to one installation");
    if (fw_dir != null and (fw_code != null or fw_vars != null)) @panic("use -Dfw-dir or explicit firmware paths");

    const host_target = b.graph.host;
    const guest = b.addOptions();
    guest.addOption(Arch, "arch", arch);
    const guest_mod = guest.createModule();

    // The image builders and launcher share the filesystem libraries with the guest.
    const mkimage_exe = b.addExecutable(.{
        .name = "mkimage",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mkimage.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    const mktar_exe = b.addExecutable(.{
        .name = "mktar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/mktar.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    mktar_exe.root_module.addImport("guest", guest_mod);

    const ext4 = b.option(bool, "ext4", "Include GPL modules for ext4 and NTFS") orelse true;
    installDistribution(b, arch, optimize, ext4);
    const ext_image = b.createModule(.{
        .root_source_file = b.path("src/ext_image.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    addLwext4(b, ext_image, &.{}, ext4);
    const ext_check = b.addExecutable(.{ .name = "extcheck", .root_module = ext_image });
    b.installArtifact(ext_check);
    const ext_run = b.addRunArtifact(ext_check);
    ext_run.addPassthruArgs();
    ext_run.has_side_effects = true;
    b.step("extcheck", "Inspect an ext volume or use --create [ext2|ext3|ext4] NEW, --protect SOURCE NEW or --export SOURCE NEW").dependOn(&ext_run.step);

    const disk_tools = b.createModule(.{
        .root_source_file = b.path("src/disk_tools.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    addFatFs(b, disk_tools, &.{});
    mkimage_exe.root_module.addImport("disk_tools", disk_tools);
    const checker = b.addExecutable(.{
        .name = "fatcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fatcheck.zig"),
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
            .root_source_file = b.path("tools/prune.zig"),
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
            .root_source_file = b.path("tools/qemu_runner.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });

    const profile = b.addOptions();
    profile.addOption(bool, "ntfs", ext4);
    qemu_runner_exe.root_module.addOptions("profile", profile);
    addLwext4(b, qemu_runner_exe.root_module, &.{}, ext4);
    qemu_runner_exe.root_module.addImport("guest", guest_mod);
    qemu_runner_exe.root_module.addImport("disk_tools", disk_tools);

    // An opt-in loopback peer for interactive transfers and measurements.
    const echo_step = b.step("tcp-echo", "Serve TCP echo on host loopback port 53538");
    const echo = b.addRunArtifact(qemu_runner_exe);
    echo.addArg("--tcp-echo");
    echo_step.dependOn(&echo.step);

    // Build deterministic USTAR initrd archive (`/boot/initrd.tar`) containing cross-compiled U-mode apps.
    const user_target = resolveUserTarget(b, arch);
    const abi_mod = b.createModule(.{
        .root_source_file = b.path("src/abi/mod.zig"),
    });
    abi_mod.addImport("guest", guest_mod);
    const initrd_tar = buildInitrd(b, mktar_exe, user_target, abi_mod, arch, optimize) orelse return;
    const install_initrd = b.addInstallFile(initrd_tar, "img/initrd.tar");
    b.getInstallStep().dependOn(&install_initrd.step);
    b.step("initrd", "Install only the selected guest userland").dependOn(&install_initrd.step);

    // Build normal kernel image (`zig build` / `zig build run`) and ktest image (`zig build test-qemu`).
    const normal_img = buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, guest_mod, arch, optimize, if (ktest) .selftest else .normal, clock, ext4);
    const install_img = b.addInstallFile(normal_img.disk_img, b.fmt("img/{s}", .{arch.image(b, false)}));
    b.getInstallStep().dependOn(&install_img.step);
    b.installArtifact(normal_img.kernel_exe);

    // Interactive QEMU run step.
    const run_step = b.step("run", "Boot Cater in interactive QEMU (Flanterm + serial)");
    const DataFs = enum { fat12, fat16, fat32, exfat, ext2, ext3, ext4 };
    const data_fs = b.option(DataFs, "data-fs", "Interactive filesystem (fat12, fat16, fat32, exfat, ext2, ext3 or ext4)") orelse .fat32;
    const media = b.option([]const u8, "media", "Read-only ISO 9660 or NTFS volume for /media");
    const run_qemu = b.addRunArtifact(qemu_runner_exe);
    if (!ktest and data_fs != .fat32) run_qemu.addArg(b.fmt("--data-{s}", .{@tagName(data_fs)}));
    if (media) |path| run_qemu.addArgs(&.{ "--media-image", path });
    run_qemu.addArgs(irq_args);
    run_qemu.addArg("--image");
    run_qemu.addFileArg(normal_img.disk_img);
    run_qemu.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}) });
    if (ktest) run_qemu.addArgs(&.{ "--test", "--clock", @tagName(clock) });
    if (udp_port) |port| run_qemu.addArgs(&.{ "--udp-port", b.fmt("{d}", .{port}) });
    if (echo_port) |port| run_qemu.addArgs(&.{ "--echo-port", b.fmt("{d}", .{port}) });
    if (qemu) |path| run_qemu.addArgs(&.{ "--qemu", path });
    if (virtio_pci) run_qemu.addArg("--virtio-pci");
    if (!virtio_rng) run_qemu.addArg("--no-rng");
    if (!virtio_net) run_qemu.addArg("--no-net");
    if (net_links > 1) run_qemu.addArgs(&.{ "--net-links", b.fmt("{d}", .{net_links}) });
    if (fw_code) |p| run_qemu.addArgs(&.{ "--fw-code", p });
    if (fw_dir) |p| run_qemu.addArgs(&.{ "--fw-dir", p });
    if (fw_vars) |p| run_qemu.addArgs(&.{ "--fw-vars", p });
    run_step.dependOn(&run_qemu.step);

    // Only the dedicated PCI fixture image can reset firmware assignments.
    inline for (.{ BootMode.selftest, BootMode.pci_assignment }) |mode| {
        const assignment = mode == .pci_assignment;
        const image = buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, guest_mod, arch, optimize, mode, clock, ext4);
        const step = if (assignment)
            b.step("test-pci", "Restore PCI bus numbers, memory BARs and bridge windows across two test boots")
        else
            b.step("test-qemu", "Run headless SMP, storage and network tests across two QEMU boots");
        const runner = b.addRunArtifact(qemu_runner_exe);
        runner.addArgs(irq_args);
        runner.addArg("--image");
        runner.addFileArg(image.disk_img);
        runner.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}), "--test", "--clock", @tagName(clock) });
        if (qemu) |path| runner.addArgs(&.{ "--qemu", path });
        if (assignment or virtio_pci) runner.addArg("--virtio-pci");
        if (assignment) runner.addArg("--pci-assignment");
        if (!virtio_rng) runner.addArg("--no-rng");
        if (fw_code) |p| runner.addArgs(&.{ "--fw-code", p });
        if (fw_dir) |p| runner.addArgs(&.{ "--fw-dir", p });
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
        step.dependOn(&runner.step);
    }

    const interactive = if (ktest) buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, guest_mod, arch, optimize, .normal, clock, ext4).disk_img else normal_img.disk_img;
    inline for (.{
        .{ "msix", "Check dedicated messages and shared PCI pins on four Ethernet links" },
        .{ "links", "Verify offline routing, two Ethernet adapters, Linux queries and concurrent traffic" },
        .{ "groups", "Verify IPv4 broadcast, multicast and IGMP on an isolated Ethernet link" },
        .{ "ipv6", "Verify IPv6 discovery, routing, UDP and MLD on an isolated Ethernet link" },
        .{ "exchange", "Exchange files on a private disk (-- save|check ID)" },
        .{ "fat12", "Check a private fat12 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "fat16", "Check a private fat16 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "fat32", "Check a private fat32 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "exfat", "Check a private exfat disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext2", "Check a private ext2 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext3", "Check a private ext3 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "ext4", "Check a private ext4 disk over two boots (-- [--seed IMAGE] [--save NEW])" },
        .{ "media", "Read a separate -Dmedia image and copy files to a private -Ddata-fs disk" },
        .{ "services", "Check PID 1 service control and persistent startup across two normal boots" },
    }) |fixture| {
        const step = b.step("test-" ++ fixture[0], fixture[1]);
        const runner = b.addRunArtifact(qemu_runner_exe);
        const mixed = comptime std.mem.eql(u8, fixture[0], "msix");
        if (mixed) {
            switch (arch) {
                .riscv64 => runner.addArgs(&.{ "--irq", "imsic", "--imsic-guests", "7" }),
                .aarch64 => runner.addArgs(&.{ "--irq", "gicv3" }),
                .x86_64 => runner.addArgs(&.{ "--irq", "ioapic" }),
            }
        } else runner.addArgs(irq_args);
        runner.addArg("--image");
        runner.addFileArg(interactive);
        runner.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}) });
        if (qemu) |path| runner.addArgs(&.{ "--qemu", path });
        if (mixed or virtio_pci) runner.addArg("--virtio-pci");
        if (!virtio_rng) runner.addArg("--no-rng");
        if (fw_code) |p| runner.addArgs(&.{ "--fw-code", p });
        if (fw_dir) |p| runner.addArgs(&.{ "--fw-dir", p });
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
        if (comptime std.mem.eql(u8, fixture[0], "media")) {
            if (media) |path| runner.addArgs(&.{ "--media-image", path });
            runner.addArg(b.fmt("--data-{s}", .{@tagName(data_fs)}));
        }
        runner.addArg("--" ++ fixture[0]);
        if (comptime std.mem.eql(u8, fixture[0], "exchange") or @hasField(DataFs, fixture[0])) runner.addPassthruArgs();
        step.dependOn(&runner.step);
    }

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
        if (std.mem.eql(u8, path, "src/host_tests.zig")) {
            addLwext4(b, t.root_module, &.{}, ext4);
            addFatFs(b, t.root_module, &.{});
            addMedia(b, t.root_module, &.{}, ext4);
        }
        if (std.mem.eql(u8, path, "tools/host_tests.zig")) t.root_module.addImport("disk_tools", disk_tools);
        t.root_module.addImport("guest", guest_mod);
        if (std.mem.startsWith(u8, path, "user/")) t.root_module.addImport("cater_abi", abi_mod);
        const tests = b.addRunArtifact(t);
        if (std.mem.eql(u8, path, "tools/layers.zig")) {
            // The import check reads source trees outside its build graph.
            tests.setCwd(b.path("."));
            tests.has_side_effects = true;
        }
        test_step.dependOn(&tests.step);
    }

    // Code formatting steps.
    const fmt_paths = [_]std.Build.LazyPath{
        b.path("build.zig"),
        b.path("src"),
        b.path("tools"),
        b.path("user"),
    };

    const fmt_step = b.step("fmt", "Format all Zig source files in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = &fmt_paths }).step);

    const fmt_check_step = b.step("fmt-check", "Verify all Zig source files match zig fmt");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = &fmt_paths, .check = true }).step);

    // Git pre-commit hook installation helper.
    const setup_hooks_step = b.step("setup-hooks", "Configure Git core.hooksPath to scripts/git-hooks");
    setup_hooks_step.dependOn(&b.addSystemCommand(&.{ "git", "config", "core.hooksPath", "scripts/git-hooks" }).step);
}

const BuiltKernel = struct {
    kernel_exe: *std.Build.Step.Compile,
    disk_img: std.Build.LazyPath,
};

fn buildInitrd(
    b: *std.Build,
    mktar_exe: *std.Build.Step.Compile,
    user_target: std.Build.ResolvedTarget,
    abi_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
) ?std.Build.LazyPath {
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

    const run_mktar = b.addRunArtifact(mktar_exe);
    run_mktar.addArgs(&.{
        "--dir",    "bin",
        "--dir",    "lib",
        "--dir",    "usr",
        "--dir",    "usr/bin",
        "--dir",    "etc",
        "--dir",    "tmp",
        "--dir",    "dev",
        "--dir",    "proc",
        "--dir",    "data",
        "--dir",    "media",
        "--inline", "etc/motd=Welcome to Cater Kernel\n",
        "--inline", "etc/hosts=127.0.0.1 localhost\n",
    });

    // DWARF for every executable would fill the boot partition even when
    // the loadable segments fit easily. Leave one program intact on request.
    const symbols = b.option([]const u8, "user-symbols", "Keep debug information for a named Cater app in the initrd");
    var matched = false;
    for (artifacts.user_apps) |app_name| {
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
    const alpine = b.dependency("alpine", .{});
    run_mktar.addArg("--alpine");
    run_mktar.addFileArg(alpine.path(b.fmt("{s}/alpine-minirootfs-3.24.4-{s}.tar.gz", .{ @tagName(arch), @tagName(arch) })));
    run_mktar.addArg("--file");
    run_mktar.addPrefixedFileArg("etc/musl-COPYRIGHT=", b.graph.path(.zig_lib, "libc/musl/COPYRIGHT"));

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
    run_mktar.addArg("--out");
    return run_mktar.addOutputFileArg("initrd.tar");
}

fn installDistribution(b: *std.Build, arch: Arch, optimize: std.lang.Optimize, ext4: bool) void {
    const profile = if (ext4) "ext4" else "lean";
    const sources = b.step("sources", "Collect the kernel and host tool sources, licenses and pinned C dependencies");
    const notes = b.step("licenses", "Install notices for the selected kernel and host tools");
    b.getInstallStep().dependOn(notes);
    sources.dependOn(notes);
    const pins = b.dependency("lwext4", .{});
    const label = b.fmt("share/cater/{s}", .{profile});
    const recipe = b.addWriteFiles().add("BUILD.txt", b.fmt("Zig 0.17.1\nzig build -j1 -Darch={s} -Doptimize={s} -Dext4={}\nSee DISTRIBUTION.md and the pinned versions in build.zig.zon.\n", .{ @tagName(arch), @tagName(optimize), ext4 }));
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
    inline for (.{ "src", "tools", "user", "config", "linker" }) |dir| {
        sources.dependOn(&b.addInstallDirectory(.{
            .source_dir = b.path(dir),
            .install_dir = .prefix,
            .install_subdir = b.pathJoin(&.{ "source", dir }),
        }).step);
    }
}

fn addMedia(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8, full: bool) void {
    mod.addIncludePath(b.path("src/lib/fs_env"));
    mod.addIncludePath(b.dependency("lib9660", .{}).path(""));
    const common = if (target_flags.len != 0) target_flags else &[_][]const u8{ "-O2", "-ffreestanding", "-fno-stack-protector" };
    const iso_flags = std.mem.concat(b.allocator, []const u8, &.{
        common, &.{ "-fwrapv", "-std=c11" }, if (full) &.{"-DCATER_WITH_NTFS"} else &.{},
    }) catch @panic("out of memory");
    mod.addCSourceFile(.{ .file = b.path("src/subsystems/vfs/iso9660_bridge.c"), .flags = iso_flags });
    if (!full) return;
    const ntfs = b.dependency("ntfs3g", .{});
    mod.addIncludePath(ntfs.path("include/ntfs-3g"));
    // Restrict errno and the embedded profile to the NTFS translation units.
    const ntfs_flags = std.mem.concat(b.allocator, []const u8, &.{
        common,
        &.{
            "-std=gnu11",                    "-fwrapv",            "-ffunction-sections", "-fdata-sections",
            "-Wno-address-of-packed-member", "-U_WIN32",           "-U_MSC_VER",          "-Ulinux",
            "-DHAVE_CONFIG_H=1",             "-Isrc/lib/ntfs_env",
        },
    }) catch @panic("out of memory");
    mod.addCSourceFile(.{ .file = b.path("src/subsystems/vfs/ntfs_bridge.c"), .flags = ntfs_flags });
    mod.addCSourceFiles(.{ .root = ntfs.path("libntfs-3g"), .files = &.{
        "acls.c",     "attrib.c",   "attrlist.c", "bitmap.c", "bootsect.c", "cache.c",     "collate.c",
        "compress.c", "debug.c",    "device.c",   "dir.c",    "ea.c",       "index.c",     "inode.c",
        "lcnalloc.c", "logfile.c",  "mft.c",      "misc.c",   "mst.c",      "object_id.c", "reparse.c",
        "runlist.c",  "security.c", "unistr.c",   "volume.c",
    }, .flags = ntfs_flags });
}

fn addFatFs(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8) void {
    const dep = b.dependency("fatfs", .{});
    mod.addIncludePath(b.path("src/lib/fs_env"));
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path(""));
    const flags = std.mem.concat(b.allocator, []const u8, &.{
        if (target_flags.len != 0) target_flags else &.{ "-std=c11", "-O2", "-ffreestanding", "-fno-stack-protector" },
        &.{ "-U_WIN32", "-DZEPHYR_CONFIG_OVERRIDE=cater_fat.h" },
    }) catch @panic("out of memory");
    // The private bridge includes ff.c to keep FatFs windows inside C.
    mod.addCSourceFile(.{ .file = b.path("src/subsystems/vfs/fatfs_bridge.c"), .flags = flags });
    mod.addCSourceFile(.{ .file = dep.path("option/ffunicode.c"), .flags = flags });
}

fn addLwext4(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8, ext4: bool) void {
    const dep = b.dependency("lwext4", .{});
    mod.addIncludePath(b.path("src/lib/fs_env"));
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path("src"));
    const flags = std.mem.concat(b.allocator, []const u8, &.{
        if (target_flags.len != 0) target_flags else &.{ "-std=c99", "-O2", "-ffreestanding", "-fno-stack-protector" },
        &.{
            "-DCONFIG_USE_DEFAULT_CFG=1", "-DCONFIG_HAVE_OWN_ERRNO=1",
            "-DCONFIG_DEBUG_PRINTF=0",    "-DCONFIG_DEBUG_ASSERT=0",
            "-DCONFIG_USE_USER_MALLOC=1", "-include",
            "src/lib/fs_env/stdlib.h",
        },
        if (ext4) &.{} else &.{ "-DCONFIG_EXT_FEATURE_SET_LVL=3", "-DCONFIG_EXTENTS_ENABLE=0", "-DCONFIG_XATTR_ENABLE=0" },
    }) catch @panic("out of memory");
    // lwext4_bridge.c includes ext4.c and ext4_fs.c for the inode-level API.
    mod.addCSourceFile(.{ .file = b.path("src/subsystems/vfs/lwext4_bridge.c"), .flags = flags });
    mod.addCSourceFiles(.{ .root = dep.path("src"), .files = &.{
        "ext4_balloc.c",   "ext4_bcache.c", "ext4_bitmap.c", "ext4_block_group.c",
        "ext4_blockdev.c", "ext4_crc32.c",  "ext4_dir.c",    "ext4_dir_idx.c",
        "ext4_hash.c",     "ext4_ialloc.c", "ext4_inode.c",  "ext4_journal.c",
        "ext4_mkfs.c",     "ext4_super.c",  "ext4_trans.c",
    }, .flags = flags });
    if (ext4) mod.addCSourceFiles(.{
        .root = dep.path("src"),
        .files = &.{ "ext4_extent.c", "ext4_xattr.c" },
        .flags = flags,
    });
}

fn buildKernelAndImage(
    b: *std.Build,
    mkimage_exe: *std.Build.Step.Compile,
    initrd_tar: std.Build.LazyPath,
    abi_mod: *std.Build.Module,
    guest_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    mode: BootMode,
    clock: Clock,
    ext4: bool,
) BuiltKernel {
    const kernel_target = resolveKernelTarget(b, arch);
    const limine_dep = b.dependency("limine", .{});
    const flanterm_dep = b.dependency("flanterm", .{});
    const dtc_dep = b.dependency("dtc", .{});

    const opts = b.addOptions();
    const ktest = mode != .normal;
    opts.addOption(bool, "ktest", ktest);
    opts.addOption(bool, "pci_assignment", mode == .pci_assignment);
    opts.addOption(Clock, "clock", clock);
    opts.addOption(Arch, "arch", arch);

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = kernel_target,
        .optimize = optimize,
        .code_model = switch (arch) {
            .riscv64 => .medany,
            .aarch64 => .small,
            .x86_64 => .kernel,
        },
        .omit_frame_pointer = false,
        .red_zone = false,
        .pic = false,
        .link_libc = false,
        .stack_protector = false,
        .stack_check = false,
    });
    kernel_mod.addImport("cater_abi", abi_mod);
    kernel_mod.addOptions("build_options", opts);
    kernel_mod.addImport("guest", guest_mod);

    kernel_mod.addAssemblyFile(b.path(b.fmt("src/boot/entry_{s}.S", .{@tagName(arch)})));
    for ([_][]const u8{ "trap_entry.S", "context.S", "ap_entry.S" }) |source| {
        kernel_mod.addAssemblyFile(b.path(b.fmt("src/hal/arch/{s}/{s}", .{ @tagName(arch), source })));
    }

    const common_flags = [_][]const u8{ "-std=c99", "-ffreestanding", "-fno-stack-protector", "-fno-pic", "-O2" };
    const freestanding_c_flags: []const []const u8 = switch (arch) {
        .riscv64 => &(common_flags ++ .{ "-mcmodel=medany", "-mno-relax" }),
        .aarch64 => &(common_flags ++ .{"-mgeneral-regs-only"}),
        .x86_64 => &(common_flags ++ .{ "-mcmodel=kernel", "-mno-red-zone", "-mgeneral-regs-only" }),
    };

    addFatFs(b, kernel_mod, freestanding_c_flags);
    addLwext4(b, kernel_mod, freestanding_c_flags, ext4);
    addMedia(b, kernel_mod, freestanding_c_flags, ext4);

    // Compile freestanding Flanterm ANSI framebuffer terminal library.
    kernel_mod.addIncludePath(flanterm_dep.path("src"));
    kernel_mod.addCSourceFiles(.{
        .root = flanterm_dep.path("src"),
        .files = &.{
            "flanterm.c",
            "flanterm_backends/fb.c",
        },
        .flags = freestanding_c_flags,
    });

    // Compile official dtc/libfdt with our freestanding libfdt_env.h pre-included so its
    // LIBFDT_ENV_H include guard supersedes dtc/libfdt/libfdt_env.h without modifying upstream files.
    const libfdt_c_flags = std.mem.concat(b.allocator, []const u8, &.{
        freestanding_c_flags,
        &.{ "-include", "src/lib/fdt_env/libfdt_env.h" },
    }) catch @panic("out of memory");
    kernel_mod.addIncludePath(b.path("src/lib/fdt_env"));
    kernel_mod.addIncludePath(dtc_dep.path("libfdt"));
    kernel_mod.addCSourceFiles(.{
        .root = dtc_dep.path("libfdt"),
        .files = &.{
            "fdt.c",
            "fdt_ro.c",
            "fdt_rw.c",
            "fdt_wip.c",
            "fdt_addresses.c",
            "fdt_strerror.c",
        },
        .flags = libfdt_c_flags,
    });

    const kernel_exe = b.addExecutable(.{
        .name = if (ktest) "cater-ktest.elf" else "cater.elf",
        .root_module = kernel_mod,
        .use_llvm = if (arch == .x86_64) true else null,
    });
    kernel_exe.setLinkerScript(b.path("linker/kernel.ld"));
    kernel_exe.bundle_compiler_rt = true;
    kernel_exe.entry = .{ .symbol_name = "_start" };
    kernel_exe.link_gc_sections = false;

    const run_mkimage = b.addRunArtifact(mkimage_exe);
    run_mkimage.addArg("--efi");
    run_mkimage.addFileArg(limine_dep.path(arch.efi()));
    run_mkimage.addArgs(&.{ "--efi-name", arch.efi() });
    run_mkimage.addArg("--conf");
    run_mkimage.addFileArg(b.path("config/limine.conf"));
    run_mkimage.addArg("--kernel");
    run_mkimage.addArtifactArg(kernel_exe);
    run_mkimage.addArg("--initrd");
    run_mkimage.addFileArg(initrd_tar);
    run_mkimage.addArg("--out");
    const disk_img = run_mkimage.addOutputFileArg(arch.image(b, ktest));

    return .{
        .kernel_exe = kernel_exe,
        .disk_img = disk_img,
    };
}

fn resolveUserTarget(b: *std.Build, arch: Arch) std.Build.ResolvedTarget {
    return switch (arch) {
        .x86_64 => b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .freestanding, .abi = .none }),
        .aarch64 => b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .freestanding, .abi = .none }),
        .riscv64 => blk: {
            var disabled = std.Target.Cpu.Feature.Set.empty;
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.f));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.d));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.v));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.relax));

            var enabled = std.Target.Cpu.Feature.Set.empty;
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.m));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.a));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.c));

            break :blk b.resolveTargetQuery(.{
                .cpu_arch = .riscv64,
                .os_tag = .freestanding,
                .abi = .none,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv64 },
                .cpu_features_sub = disabled,
                .cpu_features_add = enabled,
            });
        },
    };
}

fn resolveKernelTarget(b: *std.Build, arch: Arch) std.Build.ResolvedTarget {
    return switch (arch) {
        .x86_64 => b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_add = std.Target.x86.featureSet(&.{.soft_float}),
            .cpu_features_sub = std.Target.x86.featureSet(&.{ .x87, .mmx, .sse, .sse2, .avx }),
        }),
        .aarch64 => b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_features_sub = std.Target.aarch64.featureSet(&.{ .fp_armv8, .neon }),
        }),
        .riscv64 => blk: {
            var disabled = std.Target.Cpu.Feature.Set.empty;
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.f));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.d));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.v));
            disabled.addFeature(@backingInt(std.Target.riscv.Feature.relax));

            var enabled = std.Target.Cpu.Feature.Set.empty;
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.m));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.a));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.c));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.zicsr));
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.zifencei));
            // Reserve x4 (tp) exclusively for Per-CPU context pointers.
            enabled.addFeature(@backingInt(std.Target.riscv.Feature.reserve_x4));

            break :blk b.resolveTargetQuery(.{
                .cpu_arch = .riscv64,
                .os_tag = .freestanding,
                .abi = .none,
                .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv64 },
                .cpu_features_sub = disabled,
                .cpu_features_add = enabled,
            });
        },
    };
}
