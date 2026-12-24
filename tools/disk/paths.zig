//! Host-side resolution of persistent Cater disks. Lookup is read-only.
//! Only the interactive launcher can create a new disk, with exclusive publication.

const std = @import("std");
const Io = std.Io;

/// The runner verifies an existing volume before allowing QEMU to write it.
pub const Disk = struct {
    path: []const u8,
    exists: bool,
};

fn stat(io: Io, dir: Io.Dir, path: []const u8) !?Io.Dir.Stat {
    return dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Prefer the new location for new volumes. Never pick between two existing
/// disks or follow a file symlink.
pub fn resolve(io: Io, dir: Io.Dir, family: []const u8) !Disk {
    inline for (.{ "fat12", "fat16", "fat32", "exfat", "ext2", "ext3", "ext4" }) |name| {
        if (std.mem.eql(u8, family, name)) {
            const current = ".cater/disks/" ++ name ++ ".img";
            const previous = "cater-" ++ name ++ ".img";
            const a = try stat(io, dir, current);
            const b = try stat(io, dir, previous);
            if (a != null and b != null) return error.ConflictingDataDisks;
            const selected = a orelse b orelse return .{ .path = current, .exists = false };
            if (selected.kind != .file) return error.InvalidDataDisk;
            return .{ .path = if (a != null) current else previous, .exists = true };
        }
    }
    return error.UnknownFilesystem;
}

test "resolve each family without creating files or directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "fat12", "fat16", "fat32", "exfat", "ext2", "ext3", "ext4" }) |name| {
        const disk = try resolve(t.io, tmp.dir, name);
        try t.expect(!disk.exists);
        try t.expect(try stat(t.io, tmp.dir, "cater-" ++ name ++ ".img") == null);
        try t.expectEqualStrings(".cater/disks/" ++ name ++ ".img", disk.path);
    }
    try t.expectError(error.UnknownFilesystem, resolve(t.io, tmp.dir, "data"));
    try t.expect(try stat(t.io, tmp.dir, ".cater") == null);
}

test "reuse a single previous family volume and refuse ambiguous disk choices" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cater-ext3.img", .data = "old" });
    const previous = try resolve(t.io, tmp.dir, "ext3");
    try t.expect(previous.exists);
    try t.expectEqualStrings("cater-ext3.img", previous.path);
    try tmp.dir.createDirPath(t.io, ".cater/disks");
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".cater/disks/ext3.img", .data = "new" });
    try t.expectError(error.ConflictingDataDisks, resolve(t.io, tmp.dir, "ext3"));
    try tmp.dir.deleteFile(t.io, "cater-ext3.img");
    const current = try resolve(t.io, tmp.dir, "ext3");
    try t.expect(current.exists);
    try t.expectEqualStrings(".cater/disks/ext3.img", current.path);
    try tmp.dir.createDirPath(t.io, ".cater/disks/fat32.img");
    try t.expectError(error.InvalidDataDisk, resolve(t.io, tmp.dir, "fat32"));
}
