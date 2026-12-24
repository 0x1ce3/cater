//! Target names, boot file names and CPU features.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");

/// Supported target architectures for Cater.
pub const Arch = enum {
    riscv64,
    aarch64,
    x86_64,

    /// Return the removable boot path basename.
    pub fn efi(self: Arch) []const u8 {
        return switch (self) {
            .riscv64 => "BOOTRISCV64.EFI",
            .aarch64 => "BOOTAA64.EFI",
            .x86_64 => "BOOTX64.EFI",
        };
    }

    /// Name the disk for this boot mode.
    pub fn image(self: Arch, b: *std.Build, ktest: bool) []const u8 {
        return b.fmt("cater-{s}{s}.img", .{ @tagName(self), if (ktest) "-ktest" else "" });
    }
};

/// Resolve a freestanding application target.
pub fn resolveUserTarget(b: *std.Build, arch: Arch) std.Build.ResolvedTarget {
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

/// Reserve CPU features and registers for the HAL.
pub fn resolveKernelTarget(b: *std.Build, arch: Arch) std.Build.ResolvedTarget {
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
