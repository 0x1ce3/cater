//! C filesystem libraries and private bridge flags.
//! Build graph only. All paths and steps belong to the current builder.

const std = @import("std");

/// Link read-only volume support.
pub fn addMedia(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8, full: bool) void {
    mod.addIncludePath(b.path("kernel/lib/fs_env"));
    mod.addIncludePath(b.dependency("lib9660", .{}).path(""));
    const common = if (target_flags.len != 0) target_flags else &[_][]const u8{ "-O2", "-ffreestanding", "-fno-stack-protector" };
    const iso_flags = std.mem.concat(b.allocator, []const u8, &.{
        common, &.{ "-fwrapv", "-std=c11" }, if (full) &.{"-DCATER_WITH_NTFS"} else &.{},
    }) catch @panic("out of memory");
    mod.addCSourceFile(.{ .file = b.path("kernel/fs/media/iso9660_bridge.c"), .flags = iso_flags });
    if (!full) return;
    const ntfs = b.dependency("ntfs3g", .{});
    mod.addIncludePath(ntfs.path("include/ntfs-3g"));
    // Restrict errno and the embedded profile to the NTFS translation units.
    const ntfs_flags = std.mem.concat(b.allocator, []const u8, &.{
        common,
        &.{
            "-std=gnu11",                    "-fwrapv",               "-ffunction-sections", "-fdata-sections",
            "-Wno-address-of-packed-member", "-U_WIN32",              "-U_MSC_VER",          "-Ulinux",
            "-DHAVE_CONFIG_H=1",             "-Ikernel/lib/ntfs_env",
        },
    }) catch @panic("out of memory");
    mod.addCSourceFile(.{ .file = b.path("kernel/fs/media/ntfs_bridge.c"), .flags = ntfs_flags });
    mod.addCSourceFiles(.{ .root = ntfs.path("libntfs-3g"), .files = &.{
        "acls.c",     "attrib.c",   "attrlist.c", "bitmap.c", "bootsect.c", "cache.c",     "collate.c",
        "compress.c", "debug.c",    "device.c",   "dir.c",    "ea.c",       "index.c",     "inode.c",
        "lcnalloc.c", "logfile.c",  "mft.c",      "misc.c",   "mst.c",      "object_id.c", "reparse.c",
        "runlist.c",  "security.c", "unistr.c",   "volume.c",
    }, .flags = ntfs_flags });
}

/// Link the FAT implementation.
pub fn addFatFs(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8) void {
    const dep = b.dependency("fatfs", .{});
    mod.addIncludePath(b.path("kernel/lib/fs_env"));
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path(""));
    const flags = std.mem.concat(b.allocator, []const u8, &.{
        if (target_flags.len != 0) target_flags else &.{ "-std=c11", "-O2", "-ffreestanding", "-fno-stack-protector" },
        &.{ "-U_WIN32", "-DZEPHYR_CONFIG_OVERRIDE=cater_fat.h" },
    }) catch @panic("out of memory");
    // The private bridge includes ff.c to keep FatFs windows inside C.
    mod.addCSourceFile(.{ .file = b.path("kernel/fs/fat/fatfs_bridge.c"), .flags = flags });
    mod.addCSourceFile(.{ .file = dep.path("option/ffunicode.c"), .flags = flags });
}

/// Link the selected ext feature set.
pub fn addLwext4(b: *std.Build, mod: *std.Build.Module, target_flags: []const []const u8, ext4: bool) void {
    const dep = b.dependency("lwext4", .{});
    mod.addIncludePath(b.path("kernel/lib/fs_env"));
    mod.addIncludePath(dep.path("include"));
    mod.addIncludePath(dep.path("src"));
    const flags = std.mem.concat(b.allocator, []const u8, &.{
        if (target_flags.len != 0) target_flags else &.{ "-std=c99", "-O2", "-ffreestanding", "-fno-stack-protector" },
        &.{
            "-DCONFIG_USE_DEFAULT_CFG=1", "-DCONFIG_HAVE_OWN_ERRNO=1",
            "-DCONFIG_DEBUG_PRINTF=0",    "-DCONFIG_DEBUG_ASSERT=0",
            "-DCONFIG_USE_USER_MALLOC=1", "-include",
            "kernel/lib/fs_env/stdlib.h",
        },
        if (ext4) &.{} else &.{ "-DCONFIG_EXT_FEATURE_SET_LVL=3", "-DCONFIG_EXTENTS_ENABLE=0", "-DCONFIG_XATTR_ENABLE=0" },
    }) catch @panic("out of memory");
    // lwext4_bridge.c includes ext4.c and ext4_fs.c for the inode-level API.
    mod.addCSourceFile(.{ .file = b.path("kernel/fs/ext/lwext4_bridge.c"), .flags = flags });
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
