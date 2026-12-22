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
    const irq = b.option(@import("tools/irq_mode.zig").Mode, "irq", "External interrupt controller (plic, aplic or imsic)") orelse .plic;
    const guests = b.option(u8, "imsic-guests", "Guest interrupt files per hart for -Dirq=imsic (0 to 7)") orelse 0;
    if (guests > 7 or (irq != .imsic and guests != 0)) @panic("invalid IMSIC guest file count");
    const msix = b.option(bool, "msix", "Expose MSI-X on PCI network and entropy devices") orelse true;
    const irq_options = [_][]const u8{ "--irq", @tagName(irq), "--imsic-guests", b.fmt("{d}", .{guests}), "--no-msix" };
    const irq_args = irq_options[0..if (msix) 4 else 5];
    const virtio_pci = b.option(bool, "virtio-pci", "Use modern PCI VirtIO devices instead of MMIO in QEMU") orelse false;
    const net_links = b.option(u8, "net-links", "Ethernet adapters in the interactive guest (1 to 4)") orelse 1;
    if (net_links < 1 or net_links > 4) @panic("-Dnet-links must be in 1..4");
    const virtio_net = b.option(bool, "virtio-net", "Attach Ethernet for interactive runs") orelse true;
    const virtio_rng = b.option(bool, "virtio-rng", "Attach a VirtIO entropy source in QEMU") orelse true;
    const clock = b.option(Clock, "clock", "Bootstrap time from the RTC, firmware only or uptime only") orelse .auto;
    const ktest = b.option(bool, "ktest", "Enable in-kernel QEMU integration self-test suite") orelse false;
    const fw_code = b.option([]const u8, "fw-code", "Override path to EDK2 UEFI code firmware");
    const fw_vars = b.option([]const u8, "fw-vars", "Override path to EDK2 UEFI vars firmware");

    const host_target = b.graph.host;

    // Host build tools (pure Zig, zero external dependencies).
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

    const fat_check = b.createModule(.{
        .root_source_file = b.path("src/fat_check.zig"),
        .target = host_target,
        .optimize = .safe,
    });
    const checker = b.addExecutable(.{
        .name = "fatcheck",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fatcheck.zig"),
            .target = host_target,
            .optimize = .safe,
        }),
    });
    checker.root_module.addImport("fat_check", fat_check);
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

    qemu_runner_exe.root_module.addImport("fat_check", fat_check);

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
    const initrd_tar = buildInitrd(b, mktar_exe, user_target, abi_mod, optimize);
    const install_initrd = b.addInstallFile(initrd_tar, "img/initrd.tar");
    b.getInstallStep().dependOn(&install_initrd.step);

    // Build normal kernel image (`zig build` / `zig build run`) and ktest image (`zig build test-qemu`).
    const normal_img = buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, arch, optimize, if (ktest) .selftest else .normal, clock);
    const install_img = b.addInstallFile(normal_img.disk_img, "img/cater-riscv64.img");
    b.getInstallStep().dependOn(&install_img.step);
    b.installArtifact(normal_img.kernel_exe);

    // Interactive QEMU run step.
    const run_step = b.step("run", "Boot Cater in interactive QEMU (Flanterm + serial)");
    const run_qemu = b.addRunArtifact(qemu_runner_exe);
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
    if (fw_vars) |p| run_qemu.addArgs(&.{ "--fw-vars", p });
    run_step.dependOn(&run_qemu.step);

    // Only the dedicated PCI fixture image can reset firmware assignments.
    inline for (.{ BootMode.selftest, BootMode.pci_assignment }) |mode| {
        const assignment = mode == .pci_assignment;
        const image = buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, arch, optimize, mode, clock);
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
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
        step.dependOn(&runner.step);
    }

    const interactive = if (ktest) buildKernelAndImage(b, mkimage_exe, initrd_tar, abi_mod, arch, optimize, .normal, clock).disk_img else normal_img.disk_img;
    inline for (.{
        .{ "msix", "Check dedicated messages and shared PCI pins on four Ethernet links" },
        .{ "links", "Verify offline routing, two Ethernet adapters, Linux queries and concurrent traffic" },
        .{ "groups", "Verify IPv4 broadcast, multicast and IGMP on an isolated Ethernet link" },
        .{ "ipv6", "Verify IPv6 discovery, routing, UDP and MLD on an isolated Ethernet link" },
    }) |fixture| {
        const step = b.step("test-" ++ fixture[0], fixture[1]);
        const runner = b.addRunArtifact(qemu_runner_exe);
        const mixed = comptime std.mem.eql(u8, fixture[0], "msix");
        if (mixed) {
            runner.addArgs(&.{ "--irq", "imsic", "--imsic-guests", "7" });
        } else runner.addArgs(irq_args);
        runner.addArg("--image");
        runner.addFileArg(interactive);
        runner.addArgs(&.{ "--smp", b.fmt("{d}", .{smp_count}), "--" ++ fixture[0] });
        if (qemu) |path| runner.addArgs(&.{ "--qemu", path });
        if (mixed or virtio_pci) runner.addArg("--virtio-pci");
        if (!virtio_rng) runner.addArg("--no-rng");
        if (fw_code) |p| runner.addArgs(&.{ "--fw-code", p });
        if (fw_vars) |p| runner.addArgs(&.{ "--fw-vars", p });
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
    optimize: std.lang.Optimize,
) std.Build.LazyPath {
    const user_sdk_mod = b.createModule(.{
        .root_source_file = b.path("user/lib/cater.zig"),
        .target = user_target,
        .optimize = optimize,
        .code_model = .medany,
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
            .code_model = .medany,
            .omit_frame_pointer = false,
            .red_zone = false,
            .pic = false,
            .link_libc = false,
            .stack_protector = false,
            .stack_check = false,
        });
        app_mod.addImport("cater", user_sdk_mod);

        const entry_mod = b.createModule(.{
            .root_source_file = b.path("user/lib/entry.zig"),
            .strip = !keep_symbols,
            .target = user_target,
            .optimize = optimize,
            .code_model = .medany,
            .omit_frame_pointer = false,
            .red_zone = false,
            .pic = false,
            .link_libc = false,
            .stack_protector = false,
            .stack_check = false,
        });
        entry_mod.addImport("cater", user_sdk_mod);
        entry_mod.addImport("app", app_mod);
        entry_mod.addAssemblyFile(b.path("user/lib/crt0_riscv64.S"));

        const app_exe = b.addExecutable(.{
            .name = app_name,
            .root_module = entry_mod,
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
    const linux = b.resolveTargetQuery(.{ .cpu_arch = .riscv64, .os_tag = .linux, .abi = .musl });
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
        "user/linux/threads.c",      "user/linux/futex.c",        "user/linux/lifecycle.c",
        "user/linux/udp_controls.c", "user/linux/local.c",        "user/linux/named.c",
        "user/linux/events.c",       "user/linux/signal_files.c", "user/linux/processes.c",
        "user/linux/terminal.c",     "user/linux/usage.c",        "user/linux/launch.c",
        "user/linux/timers.c",       "user/linux/limits.c",       "user/linux/memory.c",
        "user/linux/affinity.c",     "user/linux/scheduling.c",   "user/linux/pty.c",
        "user/linux/recording.c",    "user/linux/procfs.c",       "user/linux/monitor.c",
        "user/linux/clock.c",        "user/linux/file_times.c",   "user/linux/loopback.c",
        "user/linux/groups.c",       "user/linux/ipv6.c",         "user/linux/links.c",
        "user/linux/netlink.c",      "user/linux/transfers.c",    "user/linux/locks.c",
        "user/linux/notify.c",       "user/linux/logs.c",         "user/linux/probes.c",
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
    run_mktar.addFileArg(alpine.path("riscv64/alpine-minirootfs-3.24.4-riscv64.tar.gz"));
    run_mktar.addArg("--file");
    run_mktar.addPrefixedFileArg("etc/musl-COPYRIGHT=", b.graph.path(.zig_lib, "libc/musl/COPYRIGHT"));

    const busybox = b.dependency("busybox", .{});
    run_mktar.addArg("--busybox");
    run_mktar.addFileArg(busybox.path("latest-1/musl/riscv64/rootfs.tar.gz"));

    run_mktar.addArg("--out");
    return run_mktar.addOutputFileArg("initrd.tar");
}

fn buildKernelAndImage(
    b: *std.Build,
    mkimage_exe: *std.Build.Step.Compile,
    initrd_tar: std.Build.LazyPath,
    abi_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    mode: BootMode,
    clock: Clock,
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
        .code_model = .medany,
        .omit_frame_pointer = false,
        .red_zone = false,
        .pic = false,
        .link_libc = false,
        .stack_protector = false,
        .stack_check = false,
    });
    kernel_mod.addImport("cater_abi", abi_mod);
    kernel_mod.addOptions("build_options", opts);

    // Compile RISC-V entry trampoline, trap vector, context switch, and SMP AP entry assembly.
    kernel_mod.addAssemblyFile(b.path("src/boot/entry_riscv64.S"));
    kernel_mod.addAssemblyFile(b.path("src/hal/arch/riscv64/trap_entry.S"));
    kernel_mod.addAssemblyFile(b.path("src/hal/arch/riscv64/context.S"));
    kernel_mod.addAssemblyFile(b.path("src/hal/arch/riscv64/ap_entry.S"));

    const freestanding_c_flags = [_][]const u8{
        "-std=c99",
        "-ffreestanding",
        "-fno-stack-protector",
        "-fno-pic",
        "-mcmodel=medany",
        "-mno-relax",
        "-O2",
    };

    // Compile freestanding Flanterm ANSI framebuffer terminal library.
    kernel_mod.addIncludePath(flanterm_dep.path("src"));
    kernel_mod.addCSourceFiles(.{
        .root = flanterm_dep.path("src"),
        .files = &.{
            "flanterm.c",
            "flanterm_backends/fb.c",
        },
        .flags = &freestanding_c_flags,
    });

    // Compile official dtc/libfdt with our freestanding libfdt_env.h pre-included so its
    // LIBFDT_ENV_H include guard supersedes dtc/libfdt/libfdt_env.h without modifying upstream files.
    const libfdt_c_flags = freestanding_c_flags ++ [_][]const u8{
        "-include",
        "src/lib/fdt_env/libfdt_env.h",
    };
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
        .flags = &libfdt_c_flags,
    });

    const kernel_exe = b.addExecutable(.{
        .name = if (ktest) "cater-ktest.elf" else "cater.elf",
        .root_module = kernel_mod,
    });
    kernel_exe.setLinkerScript(b.path("linker/kernel.ld"));
    kernel_exe.bundle_compiler_rt = true;
    kernel_exe.entry = .{ .symbol_name = "_start" };
    kernel_exe.link_gc_sections = false;

    const run_mkimage = b.addRunArtifact(mkimage_exe);
    run_mkimage.addArg("--efi");
    run_mkimage.addFileArg(limine_dep.path("BOOTRISCV64.EFI"));
    run_mkimage.addArgs(&.{ "--efi-name", "BOOTRISCV64.EFI" });
    run_mkimage.addArg("--conf");
    run_mkimage.addFileArg(b.path("config/limine.conf"));
    run_mkimage.addArg("--kernel");
    run_mkimage.addArtifactArg(kernel_exe);
    run_mkimage.addArg("--initrd");
    run_mkimage.addFileArg(initrd_tar);
    run_mkimage.addArg("--out");
    const disk_img = run_mkimage.addOutputFileArg(if (ktest) "cater-riscv64-ktest.img" else "cater-riscv64.img");

    return .{
        .kernel_exe = kernel_exe,
        .disk_img = disk_img,
    };
}

fn resolveUserTarget(b: *std.Build, arch: Arch) std.Build.ResolvedTarget {
    return switch (arch) {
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
