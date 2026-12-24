//! Linux ABI metadata and directory records. Padding is explicit and
//! names returned by the decoder borrow the source bytes.

const std = @import("std");
const arch = @import("guest").arch;

/// Directory entry type codes (`getdents64`).
pub const DT_UNKNOWN: u8 = 0;
/// Linux directory entry kind for a FIFO.
pub const DT_FIFO: u8 = 1;
/// Linux directory entry type for a socket.
pub const DT_SOCK: u8 = 12;
/// Linux directory entry kind for a character device.
pub const DT_CHR: u8 = 2;
/// Linux directory entry kind for a directory.
pub const DT_DIR: u8 = 4;
/// Linux directory entry kind for a regular file.
pub const DT_REG: u8 = 8;
/// Directory entry for a symbolic link.
pub const DT_LNK: u8 = 10;

/// Per-target Linux fstat and newfstatat records. All reserved bytes are zero.
pub const Stat = if (arch == .x86_64) extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_nlink: u64 = 1,
    st_mode: u32 = 0,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    __pad0: u32 = 0,
    st_rdev: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i64 = 4096,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [3]i64 = @splat(0),
} else extern struct {
    st_dev: u64 = 0,
    st_ino: u64 = 0,
    st_mode: u32 = 0,
    st_nlink: u32 = 1,
    st_uid: u32 = 0,
    st_gid: u32 = 0,
    st_rdev: u64 = 0,
    __pad1: u64 = 0,
    st_size: i64 = 0,
    st_blksize: i32 = 4096,
    __pad2: i32 = 0,
    st_blocks: i64 = 0,
    st_atime: i64 = 0,
    st_atime_nsec: i64 = 0,
    st_mtime: i64 = 0,
    st_mtime_nsec: i64 = 0,
    st_ctime: i64 = 0,
    st_ctime_nsec: i64 = 0,
    __unused: [2]u32 = .{ 0, 0 },
};

/// Explicit Unix timestamp in the 64-bit Linux statx ABI.
pub const StatxTimestamp = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: u32 = 0,
    reserved: i32 = 0,
};

/// Linux 256-byte extended metadata result. Unsupported extensions are zero.
pub const Statx = extern struct {
    stx_mask: u32 = 0,
    stx_blksize: u32 = 0,
    stx_attributes: u64 = 0,
    stx_nlink: u32 = 0,
    stx_uid: u32 = 0,
    stx_gid: u32 = 0,
    stx_mode: u16 = 0,
    spare0: u16 = 0,
    stx_ino: u64 = 0,
    stx_size: u64 = 0,
    stx_blocks: u64 = 0,
    stx_attributes_mask: u64 = 0,
    stx_atime: StatxTimestamp = .{},
    stx_btime: StatxTimestamp = .{},
    stx_ctime: StatxTimestamp = .{},
    stx_mtime: StatxTimestamp = .{},
    stx_rdev_major: u32 = 0,
    stx_rdev_minor: u32 = 0,
    stx_dev_major: u32 = 0,
    stx_dev_minor: u32 = 0,
    stx_mnt_id: u64 = 0,
    reserved: [104]u8 = @splat(0),
};

test "Linux statx fields and timestamp offsets agree with the 64-bit UAPI" {
    const t = std.testing;
    try t.expectEqual(16, @sizeOf(StatxTimestamp));
    try t.expectEqual(256, @sizeOf(Statx));
    try t.expectEqual(28, @offsetOf(Statx, "stx_mode"));
    try t.expectEqual(32, @offsetOf(Statx, "stx_ino"));
    try t.expectEqual(64, @offsetOf(Statx, "stx_atime"));
    try t.expectEqual(80, @offsetOf(Statx, "stx_btime"));
    try t.expectEqual(96, @offsetOf(Statx, "stx_ctime"));
    try t.expectEqual(112, @offsetOf(Statx, "stx_mtime"));
    try t.expectEqual(144, @offsetOf(Statx, "stx_mnt_id"));
}

/// Fixed 19-byte header of Linux `linux_dirent64` followed by a NUL-terminated name.
pub const Dirent64Header = extern struct {
    d_ino: u64 align(1) = 0,
    d_off: i64 align(1) = 0,
    d_reclen: u16 align(1) = 0,
    d_type: u8 align(1) = 0,
};

/// Checked view of a Linux getdents64 record. The caller owns the backing bytes.
pub const Dirent = struct {
    ino: u64,
    kind: u8,
    name: [:0]const u8,

    /// Advances only after validating the entire record, including its name.
    pub fn next(bytes: *[]const u8) error{InvalidRecord}!?Dirent {
        const size = @sizeOf(Dirent64Header);
        if (bytes.len == 0) return null;
        if (bytes.len < size) return error.InvalidRecord;
        const hdr = std.mem.bytesToValue(Dirent64Header, bytes.*[0..size]);
        const len = hdr.d_reclen;
        if (len < size + 2 or len % 8 != 0 or len > bytes.len) return error.InvalidRecord;
        const raw = bytes.*[size..len];
        const end = std.mem.indexOfScalar(u8, raw, 0) orelse return error.InvalidRecord;
        if (end == 0 or std.mem.indexOfScalar(u8, raw[0..end], '/') != null) return error.InvalidRecord;
        bytes.* = bytes.*[len..];
        return .{ .ino = hdr.d_ino, .kind = hdr.d_type, .name = raw[0..end :0] };
    }
};

test "unaligned directory records consume one name and reject malformed lengths and names" {
    const t = std.testing;
    var data: [49]u8 = @splat(0);
    const hdr = Dirent64Header{ .d_reclen = 24, .d_ino = 42, .d_type = DT_DIR };
    @memcpy(data[1..20], std.mem.asBytes(&hdr));
    @memcpy(data[20..23], "bin");
    @memcpy(data[25..], data[1..25]);
    var bytes: []const u8 = data[1..];
    const entry = (try Dirent.next(&bytes)).?;
    try t.expectEqual(42, entry.ino);
    try t.expectEqual(DT_DIR, entry.kind);
    try t.expectEqualStrings("bin", entry.name);
    try t.expectEqualStrings("bin", (try Dirent.next(&bytes)).?.name);
    try t.expect(try Dirent.next(&bytes) == null);
    for (1..24) |n| {
        bytes = data[1..][0..n];
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
        try t.expectEqual(n, bytes.len);
    }
    bytes = data[1..25];
    for ([_]u16{ 0, 16, 21, 32 }) |len| {
        var bad = hdr;
        bad.d_reclen = len;
        @memcpy(data[1..20], std.mem.asBytes(&bad));
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
    }
    @memcpy(data[1..20], std.mem.asBytes(&hdr));
    for ([_]*const [5]u8{ "abcde", "a/b\x00\x00", "\x00xxxx" }) |raw| {
        @memcpy(data[20..25], raw);
        try t.expectError(error.InvalidRecord, Dirent.next(&bytes));
    }
}
