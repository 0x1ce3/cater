//! Layer 3 filesystem records shared by volume codecs and live nodes.
//! Synthetic inode ids are unique within one kernel or offline process.

const std = @import("std");

/// Unified errors returned by VFS node and mount operations.
pub const VfsError = error{
    Interrupted,
    IoError,
    CrossDevice,
    LinkLoop,
    NoSpace,
    FileSizeLimit,
    FileTooLarge,
    Busy,
    NotFound,
    AlreadyExists,
    NotADirectory,
    IsADirectory,
    NotEmpty,
    ReadOnlyFs,
    InvalidPath,
    NameTooLong,
    InvalidSeek,
    BrokenPipe,
    NotConnected,
    DestinationRequired,
    ConnectionReset,
    TimedOut,
    WouldBlock,
    NotSupported,
    SocketPath,
    NoTerminal,
    OutOfMemory,
    PermissionDenied,
};

/// Classification of a VFS node.
pub const NodeKind = enum(u8) {
    file = 1,
    directory = 2,
    char_dev = 3,
    fifo = 4,
    socket = 5,
    /// Anonymous event counter, timer or readiness set.
    anonymous = 6,
    /// A link to a retained target exposed by its owning filesystem.
    symlink = 7,
};

/// Single directory entry returned by `VnodeOps.readdir`.
pub const DirEntry = struct {
    ino: u64,
    kind: NodeKind,
    name_buf: [128]u8 = @splat(0),
    name_len: u8 = 0,

    /// Returns the entry's filename slice.
    pub fn name(self: *const DirEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Initializes a `DirEntry` from `ino`, `kind`, and `entry_name`.
    pub fn init(ino: u64, kind: NodeKind, entry_name: []const u8) DirEntry {
        var entry = DirEntry{ .ino = ino, .kind = kind };
        const n = @min(entry_name.len, entry.name_buf.len);
        @memcpy(entry.name_buf[0..n], entry_name[0..n]);
        entry.name_len = @intCast(n);
        return entry;
    }
};

var next_ino: std.atomic.Value(u64) = .init(1);

/// Allocates a globally unique synthetic inode number.
pub fn allocIno() u64 {
    return next_ino.fetchAdd(1, .monotonic);
}
