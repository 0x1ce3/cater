//! Host-side preflight for a separate read-only QEMU drive. A caller
//! must keep the source offline for the duration of the guest session.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Media = @This();

dir: Io.Dir,
path: []const u8,
size: u64,
ntfs: bool,

/// Check aliases before the runner can replace the writable NVRAM bank.
/// A comma in a QEMU drive string would start a new option.
pub fn inspect(io: Io, dir: Io.Dir, path: []const u8, vars: []const u8, data: ?[]const u8, full: bool) !Media {
    if (path.len == 0 or mem.indexOfScalar(u8, path, ',') != null) return error.InvalidMediaPath;
    const st = try dir.statFile(io, path, .{});
    if (st.kind != .file or st.size < 512 or st.size % 512 != 0) return error.InvalidMediaImage;
    for ([_]?[]const u8{ vars, data }) |candidate| {
        const output = candidate orelse continue;
        const other = dir.statFile(io, output, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (other.inode == st.inode and other.size == st.size) return error.MediaIsWritableDisk;
    }
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var label: [8]u8 = undefined;
    if (try file.readPositionalAll(io, &label, 3) != label.len) return error.ImageChanged;
    const ntfs = mem.eql(u8, &label, "NTFS    ");
    if (ntfs and !full) return error.NtfsRequiresFullBuild;
    if (!ntfs and (try file.readPositionalAll(io, label[0..5], 32769) != 5 or
        !mem.eql(u8, label[0..5], "CD001"))) return error.InvalidMediaImage;
    return .{ .dir = dir, .path = path, .size = st.size, .ntfs = ntfs };
}

/// Reopen the test image on each pass to detect changes across a guest boot.
pub fn digest(self: Media, io: Io) ![32]u8 {
    const file = try self.dir.openFile(io, self.path, .{});
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var pos: u64 = 0;
    while (pos < self.size) {
        const chunk = buffer[0..@min(self.size - pos, buffer.len)];
        if (try file.readPositionalAll(io, chunk, pos) != chunk.len) return error.ImageChanged;
        hash.update(chunk);
        pos += chunk.len;
    }
    if (try file.length(io) != self.size) return error.ImageChanged;
    return hash.finalResult();
}

test "media rejects option separators, writable aliases and unknown formats" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var data: [512]u8 = @splat(0);
    const path = "test.ntfs";
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = &data });
    try t.expectError(error.InvalidMediaPath, inspect(t.io, tmp.dir, "test,readonly=off", "v", null, true));
    try t.expectError(error.MediaIsWritableDisk, inspect(t.io, tmp.dir, path, "v", path, true));
    try t.expectError(error.MediaIsWritableDisk, inspect(t.io, tmp.dir, path, path, null, true));
    try t.expectError(error.InvalidMediaImage, inspect(t.io, tmp.dir, path, "v", null, true));
    @memcpy(data[3..11], "NTFS    ");
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = &data });
    try t.expectError(error.NtfsRequiresFullBuild, inspect(t.io, tmp.dir, path, "v", null, false));
    const media = try inspect(t.io, tmp.dir, path, "v", null, true);
    try t.expect(media.ntfs);
    const before = try media.digest(t.io);
    data[300] = 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = &data });
    try t.expect(!mem.eql(u8, &before, &try media.digest(t.io)));
    try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = data[0..511] });
    try t.expectError(error.ImageChanged, media.digest(t.io));
    try t.expectError(error.InvalidMediaImage, inspect(t.io, tmp.dir, path, "v", null, true));
}
