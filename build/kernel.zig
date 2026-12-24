//! Freestanding kernel build and bootstrap options.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const Arch = @import("targets.zig").Arch;
const deps = @import("dependencies.zig");

const Clock = @import("../tools/qemu/suite_report.zig").Clock;
/// Select kernel test hooks independently of the userspace payload.
pub const BootMode = enum { normal, selftest, pci_assignment };

/// A direct kernel always embeds its archive. EFI loads modules from disk.
pub const Handoff = union(enum) {
    limine: BootMode,
    opensbi: std.Build.LazyPath,
};

/// Compile one kernel with the selected test and hardware policy.
pub fn compile(
    b: *std.Build,
    abi_mod: *std.Build.Module,
    guest_mod: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    handoff: Handoff,
    clock: Clock,
    ext4: bool,
) *std.Build.Step.Compile {
    const kernel_target = @import("targets.zig").resolveKernelTarget(b, arch);
    const flanterm_dep = b.dependency("flanterm", .{});
    const dtc_dep = b.dependency("dtc", .{});

    const opts = b.addOptions();
    const mode = if (handoff == .limine) handoff.limine else BootMode.normal;
    const ktest = mode != .normal;
    opts.addOption(bool, "opensbi", handoff == .opensbi);
    opts.addOption(bool, "ktest", ktest);
    opts.addOption(bool, "pci_assignment", mode == .pci_assignment);
    opts.addOption(Clock, "clock", clock);
    opts.addOption(Arch, "arch", arch);

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("kernel/main.zig"),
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

    const name: []const u8 = switch (handoff) {
        .limine => blk: {
            kernel_mod.addAssemblyFile(b.path(b.fmt("kernel/boot/entry_{s}.S", .{@tagName(arch)})));
            break :blk if (ktest) "cater-ktest.elf" else "cater.elf";
        },
        .opensbi => |archive| blk: {
            std.debug.assert(arch == .riscv64);
            kernel_mod.addAnonymousImport("cater_archive", .{ .root_source_file = archive });
            kernel_mod.addAssemblyFile(b.path("kernel/hal/arch/riscv64/entry_sbi.S"));
            break :blk "cater-sbi.elf";
        },
    };
    for ([_][]const u8{ "trap_entry.S", "context.S", "ap_entry.S" }) |source| {
        kernel_mod.addAssemblyFile(b.path(b.fmt("kernel/hal/arch/{s}/{s}", .{ @tagName(arch), source })));
    }

    const common_flags = [_][]const u8{ "-std=c99", "-ffreestanding", "-fno-stack-protector", "-fno-pic", "-O2" };
    const freestanding_c_flags: []const []const u8 = switch (arch) {
        .riscv64 => &(common_flags ++ .{ "-mcmodel=medany", "-mno-relax" }),
        .aarch64 => &(common_flags ++ .{"-mgeneral-regs-only"}),
        .x86_64 => &(common_flags ++ .{ "-mcmodel=kernel", "-mno-red-zone", "-mgeneral-regs-only" }),
    };

    deps.addFatFs(b, kernel_mod, freestanding_c_flags);
    deps.addLwext4(b, kernel_mod, freestanding_c_flags, ext4);
    deps.addMedia(b, kernel_mod, freestanding_c_flags, ext4);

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
        &.{ "-include", "kernel/lib/fdt_env/libfdt_env.h" },
    }) catch @panic("out of memory");
    kernel_mod.addIncludePath(b.path("kernel/lib/fdt_env"));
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
        .name = name,
        .root_module = kernel_mod,
        .use_llvm = if (arch == .x86_64) true else null,
    });
    kernel_exe.setLinkerScript(b.path("kernel/boot/kernel.ld"));
    kernel_exe.bundle_compiler_rt = true;
    kernel_exe.entry = .{ .symbol_name = "_start" };
    kernel_exe.link_gc_sections = false;

    return kernel_exe;
}
