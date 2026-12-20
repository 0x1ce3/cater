//! Unified `FileObject` embedding `ob.ObjectHeader`.
//!
//! Bridges Cater's capability-based Object Model (`src/ob/`) and POSIX file
//! descriptors (`FdTable`). Every open file, directory, device, pipe or socket
//! is a reference-counted `FileObject` (`ObjectType.file`) supporting atomic
//! stream cursor tracking, VMO export (`asVmo` for `mmap` & `file_as_vmo`), and
//! capability transfer across `Channel` IPC.
//!
//! Concurrency invariant: never holds any spinlock while invoking potentially
//! blocking `VnodeOps.read`/`write` (pipes, console RX).

const std = @import("std");
const mem = std.mem;
const Mutex = @import("../../ke/sync/mutex.zig").Mutex;
const ob = @import("../../ob/object.zig");
const mm_vmo = @import("../../mm/vmo.zig");
const vnode_mod = @import("vnode.zig");
const posix_abi = @import("../../abi/posix.zig");

pub const Vnode = vnode_mod.Vnode;
pub const VfsError = vnode_mod.VfsError;
pub const DirEntry = vnode_mod.DirEntry;
pub const NodeStat = vnode_mod.NodeStat;

/// Open file description (`ob.ObjectType.file`) referencing a retained `*Vnode`.
pub const FileObject = struct {
    /// Unified intrusive kernel object header for `HandleTable` and `Channel` transfer.
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    vnode: *Vnode,
    flags: u32,
    /// Atomic byte offset for seekable regular files.
    offset: std.atomic.Value(u64) = .init(0),
    /// Duplicates share one cursor. Directory I/O and usercopy can both block.
    dir_lock: Mutex = .{},
    dir_cursor: usize = 0,

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyFromHeader,
    };

    /// Creates a new `FileObject` retaining `vnode` (+1 ref).
    pub fn create(allocator: mem.Allocator, node: *Vnode, flags: u32) error{OutOfMemory}!*FileObject {
        const f = try allocator.create(FileObject);
        node.retain();
        f.* = .{
            .header = ob.ObjectHeader.init(.file, &object_vtable),
            .allocator = allocator,
            .vnode = node,
            .flags = flags,
        };
        return f;
    }

    /// Safely downcasts a generic `*ob.ObjectHeader` to `*FileObject`.
    pub fn fromHeader(hdr: *ob.ObjectHeader) ?*FileObject {
        return hdr.downcast(FileObject, .file);
    }

    /// Increments the atomic reference count on this `FileObject`.
    pub fn retain(self: *FileObject) void {
        self.header.retain();
    }

    /// Decrements the reference count and releases its underlying `Vnode` on zero.
    pub fn release(self: *FileObject) void {
        self.header.release();
    }

    /// Reads up to `buf.len` bytes from the current cursor, advancing `offset` for regular files.
    pub fn read(self: *FileObject, buf: []u8) VfsError!usize {
        if ((self.flags & posix_abi.O_ACCMODE) == posix_abi.O_WRONLY) {
            return error.PermissionDenied;
        }
        if (self.vnode.kind == .directory) return error.IsADirectory;
        const read_fn = self.vnode.ops.read orelse return error.NotSupported;

        const cur_off = self.offset.load(.acquire);
        const n = try read_fn(self.vnode, cur_off, buf);
        if (self.vnode.kind == .file and n > 0) {
            _ = self.offset.fetchAdd(@as(u64, n), .acq_rel);
        }
        return n;
    }

    /// Writes `data` at the current cursor (or EOF when `O_APPEND` is set).
    pub fn write(self: *FileObject, data: []const u8) VfsError!usize {
        const acc = self.flags & posix_abi.O_ACCMODE;
        if (acc == posix_abi.O_RDONLY) {
            return error.PermissionDenied;
        }
        if (self.vnode.kind == .directory) return error.IsADirectory;
        const write_fn = self.vnode.ops.write orelse return error.ReadOnlyFs;

        var cur_off = self.offset.load(.acquire);
        if (self.vnode.kind == .file and (self.flags & posix_abi.O_APPEND) != 0) {
            if (self.vnode.ops.append) |append| {
                const end = try append(self.vnode, data);
                self.offset.store(end, .release);
                return data.len;
            }
            cur_off = self.vnode.ops.stat(self.vnode).size;
            self.offset.store(cur_off, .release);
        }
        const n = try write_fn(self.vnode, cur_off, data);
        if (self.vnode.kind == .file and n > 0) {
            self.offset.store(cur_off + @as(u64, n), .release);
        }
        return n;
    }

    /// Repositions a regular file or restores a directory entry offset.
    pub fn seek(self: *FileObject, delta: i64, whence: u32) VfsError!u64 {
        if (self.vnode.kind == .fifo or self.vnode.kind == .char_dev or self.vnode.kind == .socket) {
            return error.InvalidSeek;
        }
        if (self.vnode.kind == .directory) {
            self.dir_lock.lock();
            defer self.dir_lock.unlock();
            const start: i64 = switch (whence) {
                posix_abi.SEEK_SET => 0,
                posix_abi.SEEK_CUR => @intCast(self.dir_cursor),
                else => return error.InvalidSeek,
            };
            const index = std.math.add(i64, start, delta) catch return error.InvalidSeek;
            if (index < 0) return error.InvalidSeek;
            self.dir_cursor = @intCast(index);
            return self.dir_cursor;
        }
        const base: i64 = switch (whence) {
            posix_abi.SEEK_SET => 0,
            posix_abi.SEEK_CUR => @intCast(self.offset.load(.acquire)),
            posix_abi.SEEK_END => @intCast(self.vnode.ops.stat(self.vnode).size),
            else => return error.InvalidSeek,
        };
        const target = std.math.add(i64, base, delta) catch return error.InvalidSeek;
        if (target < 0) return error.InvalidSeek;
        const next_off: u64 = @intCast(target);
        self.offset.store(next_off, .release);
        return next_off;
    }

    /// Returns node metadata (`NodeStat`).
    pub fn stat(self: *const FileObject) NodeStat {
        return self.vnode.ops.stat(self.vnode);
    }

    /// Exports this file's contents as a retained `VmObject` for `mmap` and `file_as_vmo`.
    pub fn asVmo(self: *FileObject) VfsError!*mm_vmo.VmObject {
        if (self.vnode.kind != .file) return error.NotSupported;
        if (self.flags & posix_abi.O_ACCMODE == posix_abi.O_WRONLY) return error.PermissionDenied;
        const vmo_fn = self.vnode.ops.asVmo orelse return error.NotSupported;
        return vmo_fn(self.vnode, self.allocator);
    }

    fn destroyFromHeader(hdr: *ob.ObjectHeader) void {
        const self: *FileObject = @fieldParentPtr("header", hdr);
        const alloc = self.allocator;
        self.vnode.release();
        alloc.destroy(self);
    }
};
