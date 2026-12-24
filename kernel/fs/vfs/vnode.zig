//! Polymorphic Virtual Filesystem Node (`Vnode`) interface.
//!
//! Layer 3 Executive VFS core defining the filesystem-agnostic operations
//! VTable implemented by archive, block and synthetic filesystems, pipes and sockets.
//! All `Vnode` lifetimes are tracked with atomic reference counting.

const std = @import("std");
const mem = std.mem;
const mm_vmo = @import("../../memory/vmo.zig");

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

/// Sample the fixed Unix clock under the owning filesystem lock.
pub fn now() @import("timestamps.zig").Stamp {
    return @import("timestamps.zig").Stamp.fromMicros(@import("../../core/time.zig").realtimeUs());
}

/// Filesystem-neutral node metadata returned by `VnodeOps.stat`.
pub const NodeStat = struct {
    ino: u64,
    kind: NodeKind,
    mode: u32,
    size: u64,
    links: u32 = 1,
    sectors_used: ?u64 = null,
    times: @import("timestamps.zig").Times = .{},
};

/// An atomic append may commit a prefix. The returned end belongs to
/// that append even when another description is already writing again.
pub const Appended = struct {
    end: u64,
    count: usize,
};

/// Clip a regular write without computing an overflowing end offset.
pub fn writePrefix(offset: u64, length: usize, ceiling: u64) error{FileSizeLimit}!usize {
    if (length == 0) return 0;
    if (offset >= ceiling) return error.FileSizeLimit;
    return @min(ceiling - offset, length);
}

/// An existing oversized file can be shrunk after the ceiling is lowered.
pub fn checkResize(old: u64, new: u64, ceiling: u64) error{FileSizeLimit}!void {
    if (new > old and new > ceiling) return error.FileSizeLimit;
}

test "size limits clip crossing writes, reject later writes and allow shrinking" {
    const t = std.testing;
    try t.expectEqual(0, try writePrefix(400, 0, 1));
    try t.expectEqual(13, try writePrefix(3, 13, 16));
    try t.expectEqual(1, try writePrefix(15, 4096, 16));
    try t.expectEqual(2, try writePrefix(std.math.maxInt(u64) - 2, 5, std.math.maxInt(u64)));
    try t.expectError(error.FileSizeLimit, writePrefix(16, 1, 16));
    try t.expectError(error.FileSizeLimit, writePrefix(0, 1, 0));
    try checkResize(100, 99, 40);
    try checkResize(100, 100, 40);
    try t.expectError(error.FileSizeLimit, checkResize(100, 101, 40));
}

/// Polymorphic operations VTable implemented by each concrete filesystem.
pub const VnodeOps = struct {
    /// Snapshot readiness without consuming input. Regular files are always ready.
    poll: ?*const fn (*Vnode, ?*@import("../../core/sync/io_wait.zig").Waiter) u16 = null,
    /// Optional caller identity for persistent poll registrations. This
    /// callback must be lock-free and stable for the duration of a syscall.
    poll_scope: ?*const fn () u64 = null,
    /// Anonymous nodes have one open description shared by all descriptor aliases.
    nonblocking: ?*const fn (*Vnode) *std.atomic.Value(bool) = null,
    /// Render a link into caller-owned storage.
    readlink: ?*const fn (*Vnode, []u8) VfsError![]const u8 = null,
    /// Pin a target without parsing mutable path text a second time.
    follow: ?*const fn (*Vnode) VfsError!*Vnode = null,
    /// Resolve a path to a retained instance after allocating the
    /// description. A failed open must leave no visible side effects.
    open_instance: ?*const fn (*Vnode, u32) VfsError!*Vnode = null,
    /// Shared devices get the nonblocking state of this open description.
    read_stream: ?*const fn (*Vnode, []u8, bool) VfsError!usize = null,
    /// Stream writers use the same description-local status flags as reads.
    write_stream: ?*const fn (*Vnode, []const u8, bool) VfsError!usize = null,
    read: ?*const fn (node: *Vnode, offset: u64, buf: []u8) VfsError!usize = null,
    write: ?*const fn (node: *Vnode, offset: u64, data: []const u8) VfsError!usize = null,
    /// Check the ceiling and commit the allowed prefix under the file lock.
    append: ?*const fn (node: *Vnode, data: []const u8, ceiling: u64) VfsError!Appended = null,
    /// Return a retained parent and optionally snapshot the child name.
    parent: ?*const fn (*Vnode, ?*DirEntry) VfsError!*Vnode = null,
    lookup: ?*const fn (dir: *Vnode, name: []const u8) VfsError!*Vnode = null,
    readdir: ?*const fn (dir: *Vnode, index: usize) VfsError!?DirEntry = null,
    create: ?*const fn (dir: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode = null,
    /// Inodes and directories of a link-capable volume share this handler.
    /// It validates the mount identity before creating another name.
    link: ?*const fn (dir: *Vnode, name: []const u8, source: *Vnode) VfsError!void = null,
    /// Store literal target text without requiring the target to exist.
    symlink: ?*const fn (dir: *Vnode, name: []const u8, target: []const u8) VfsError!void = null,
    /// Change the permissions on the inode shared by every hard link.
    chmod: ?*const fn (*Vnode, u32) VfsError!void = null,
    /// Apply owner permissions on filesystems that persist Unix modes.
    owner_access: bool = false,
    /// Create a socket inode. The transport binding is kept outside the VFS.
    create_socket: ?*const fn (dir: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode = null,
    mkdir: ?*const fn (dir: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode = null,
    /// Remove a socket only when the final component has the given inode.
    unlink_socket: ?*const fn (*Vnode, []const u8, u64) VfsError!void = null,
    unlink: ?*const fn (dir: *Vnode, name: []const u8, is_dir: bool) VfsError!void = null,
    rename: ?*const fn (*Vnode, []const u8, *Vnode, []const u8, bool) VfsError!void = null,
    sync: ?*const fn (*Vnode, u64, u64) VfsError!void = null,
    truncate: ?*const fn (node: *Vnode, new_size: u64, ceiling: u64) VfsError!void = null,
    /// Update requested timestamps as one filesystem operation.
    set_times: ?*const fn (*Vnode, @import("timestamps.zig").Update) VfsError!void = null,
    stat: *const fn (node: *Vnode) NodeStat,
    share: ?*const fn (*Vnode) VfsError!*FilePages = null,
    asVmo: ?*const fn (node: *Vnode, allocator: mem.Allocator) VfsError!*mm_vmo.VmObject = null,
    destroy: *const fn (node: *Vnode) void,
};

/// One shared backing per file identity. The provider pins its owner until
/// the final range is released, independently of the originating descriptor.
pub const FilePages = struct {
    owner: *Vnode,
    pager: @import("../../memory/address_space.zig").Pager,
    refs: std.atomic.Value(usize) = .init(1),
    release: *const fn (*FilePages) void,

    /// Called only while another mapping still owns a reference.
    pub fn retain(self: *FilePages) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    /// Write the requested file interval without any address-space lock.
    pub fn sync(self: *FilePages, offset: u64, length: u64) VfsError!void {
        try self.owner.ops.sync.?(self.owner, offset, length);
    }
};

/// Changed under the filesystem namespace lock before a move becomes
/// visible. A concurrent getcwd retries if two parent snapshots disagree.
pub var move_generation: std.atomic.Value(u64) = .init(0);

var next_ino: std.atomic.Value(u64) = .init(1);

/// Allocates a globally unique synthetic inode number.
pub fn allocIno() u64 {
    return next_ino.fetchAdd(1, .monotonic);
}

/// Reference-counted base header embedded inside every filesystem node implementation.
pub const Vnode = struct {
    ino: u64,
    kind: NodeKind,
    mode: u32,
    ops: *const VnodeOps,
    ref_count: std.atomic.Value(u32) = .init(1),
    // Shared by all vnodes for one watched inode. Unavailable on streams,
    // synthetic snapshots and device handles.
    notify_target: ?*@import("../events/notify_state.zig").Target = null,

    /// Initializes a `Vnode` with `ref_count = 1`.
    pub fn init(kind: NodeKind, mode: u32, ops: *const VnodeOps) Vnode {
        return .{
            .ino = allocIno(),
            .kind = kind,
            .mode = mode,
            .ops = ops,
            .ref_count = .init(1),
        };
    }

    /// A procfs stream may report a regular file type without providing
    /// random byte access. Such records cannot back a mapping or pread.
    pub fn hasByteOffsets(self: *const Vnode) bool {
        return self.kind == .file and (self.ops.read != null or self.ops.write != null);
    }

    /// Enforce the guest's single owner identity on Unix-mode volumes.
    /// Existing open descriptions retain the access granted at open time.
    pub fn require(self: *Vnode, mask: u32) VfsError!void {
        if (!self.ops.owner_access or mask == 0) return;
        if ((self.ops.stat(self).mode >> 6) & mask != mask) return error.PermissionDenied;
    }

    /// Increments the atomic reference count on this node.
    pub fn retain(self: *Vnode) void {
        const prev = self.ref_count.fetchAdd(1, .monotonic);
        std.debug.assert(prev >= 1);
    }

    /// Decrements the atomic reference count and destroys the node upon reaching zero.
    pub fn release(self: *Vnode) void {
        const prev = self.ref_count.fetchSub(1, .acq_rel);
        std.debug.assert(prev >= 1);
        if (prev == 1) {
            self.ops.destroy(self);
        }
    }
};

/// Calculate the whole permitted range before splitting it into I/O pages.
/// Different opens can refer to the same inode, including after a rename.
pub fn copyLength(src: u64, dst: u64, requested: u64, size: u64, ceiling: u64, same: bool) error{ FileOffsetOverflow, InvalidArgument, FileSizeLimit }!usize {
    const max = std.math.maxInt(i64);
    if (src > max or dst > max or requested > max - @max(src, dst)) return error.FileOffsetOverflow;
    const n = try writePrefix(dst, @min(requested, size -| src), ceiling);
    if (same and @max(src, dst) - @min(src, dst) < n) return error.InvalidArgument;
    return n;
}

test "copy ranges reject overlap beyond a page and accept adjacent intervals" {
    const t = std.testing;
    const max = std.math.maxInt(i64);
    try t.expectError(error.InvalidArgument, copyLength(0, 4096, 4097, 8192, max, true));
    try t.expectError(error.InvalidArgument, copyLength(4096, 0, 4097, 8193, max, true));
    try t.expectEqual(4096, try copyLength(0, 4096, 4097, 4096, max, true));
    try t.expectEqual(4, try copyLength(0, 4, 10, 10, 8, true));
    try t.expectEqual(12, try copyLength(0, 0, 12, 14, max, false));
    try t.expectEqual(0, try copyLength(35, 35, 7, 35, max, true));
    try t.expectError(error.FileOffsetOverflow, copyLength(0, max - 1, 2, 7, max, false));
    try t.expectError(error.FileOffsetOverflow, copyLength(max, 0, 1, 7, max, false));
}
