//! Compose EFI disks and direct RISC-V kernels from explicit archives.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");
const Arch = @import("targets.zig").Arch;

const kernel = @import("kernel.zig");
const Clock = @import("../tools/qemu/suite_report.zig").Clock;

/// Outputs of one image build.
pub const BuiltKernel = struct {
    kernel_exe: *std.Build.Step.Compile,
    disk_img: std.Build.LazyPath,
};

/// The launcher selects an explicit payload even when several steps run together.
pub const Set = struct {
    selected: BuiltKernel,
    system: BuiltKernel,
    verification: BuiltKernel,
    selftest: BuiltKernel,
    pci_assignment: BuiltKernel,
};

/// Build graph inputs shared by all boot modes.
pub const Config = struct {
    mkimage: *std.Build.Step.Compile,
    abi: *std.Build.Module,
    guest: *std.Build.Module,
    arch: Arch,
    optimize: std.lang.Optimize,
    clock: Clock,
    ext4: bool,

    /// Provide one flat-image source for all boards using the SBI handoff.
    pub fn installOpenSbi(self: Config, b: *std.Build, archive: std.Build.LazyPath) void {
        const exe = kernel.compile(b, self.abi, self.guest, self.arch, self.optimize, .{ .opensbi = archive }, self.clock, self.ext4);
        const step = b.step("opensbi", "Build the single-hart RISC-V kernel with embedded Cater programs");
        step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }

    /// Pair an EFI boot mode with a deterministic archive.
    pub fn make(self: Config, b: *std.Build, initrd_tar: std.Build.LazyPath, mode: kernel.BootMode) BuiltKernel {
        const arch = self.arch;
        const kernel_exe = kernel.compile(b, self.abi, self.guest, arch, self.optimize, .{ .limine = mode }, self.clock, self.ext4);
        const limine_dep = b.dependency("limine", .{});
        const run_mkimage = b.addRunArtifact(self.mkimage);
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
        const disk_img = run_mkimage.addOutputFileArg(arch.image(b, mode != .normal));

        return .{
            .kernel_exe = kernel_exe,
            .disk_img = disk_img,
        };
    }
};
