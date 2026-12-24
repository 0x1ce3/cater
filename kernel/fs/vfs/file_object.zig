//! Unified `FileObject` embedding `ob.ObjectHeader`.
//!
//! Bridges Cater's capability-based Object Model (`kernel/objects/`) and POSIX file
//! descriptors (`FdTable`). Every open file, directory, device, pipe or socket
//! is a reference-counted `FileObject` (`ObjectType.file`) supporting serialized
//! stream cursor tracking, VMO export (`asVmo` for `mmap` & `file_as_vmo`), and
//! capability transfer across `Channel` IPC.
//!
//! Concurrency invariant: never holds any spinlock while invoking potentially
//! blocking `VnodeOps.read`/`write` (pipes, console RX).

const std = @import("std");
const notify = @import("notify.zig");
const event = @import("cater_abi").inotify;
const mem = std.mem;
const Mutex = @import("../../core/sched/mutex.zig").Mutex;
const ob = @import("../../objects/object.zig");
const mm_vmo = @import("../../memory/vmo.zig");
const vnode_mod = @import("vnode.zig");
const posix_abi = @import("cater_abi").posix;

/// Reference-counted filesystem node behind an open description.
pub const Vnode = vnode_mod.Vnode;
/// Filesystem failures exposed to open file operations.
pub const VfsError = vnode_mod.VfsError;
/// One named directory record.
pub const DirEntry = vnode_mod.DirEntry;
/// Metadata returned by the underlying node.
pub const NodeStat = vnode_mod.NodeStat;

/// Open file description (`ob.ObjectType.file`) referencing a retained `*Vnode`.
pub const FileObject = struct {
    /// Unified intrusive kernel object header for `HandleTable` and `Channel` transfer.
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    vnode: *Vnode,
    flags: u32,
    /// Separate opens of the same device must keep independent status flags.
    stream_nonblocking: std.atomic.Value(bool),
    /// Serialize cursor selection, blocking I/O and advancement across dup and fork.
    cursor_lock: Mutex = .{},
    offset: u64 = 0,
    dir_cursor: usize = 0,
    /// Incoming links. A retained file outlives any snapshot in progress.
    observers: std.DoublyLinkedList = .{},

    /// Weak observers share a rank-3 lock with final release. A callback
    /// must unlink its own entry without retaining the closing file.
    pub const Observer = struct {
        node: std.DoublyLinkedList.Node = .{},
        closedLocked: *const fn (*Observer) void,
    };
    /// Serialize weak reference promotion with final close.
    pub var observer_lock = @import("../../core/sync/spinlock.zig").IrqSpinLock.init(.object_handle);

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
            .stream_nonblocking = .init(flags & posix_abi.O_NONBLOCK != 0),
        };
        notify.activity(node, event.IN_OPEN);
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

    /// Duplicated descriptors share status changes, including across fork.
    pub fn nonblockingFlag(self: *FileObject) ?*std.atomic.Value(bool) {
        if (self.vnode.ops.read_stream != null or self.vnode.ops.write_stream != null) return &self.stream_nonblocking;
        const get = self.vnode.ops.nonblocking orelse return null;
        return get(self.vnode);
    }

    /// Reads up to `buf.len` bytes from the current cursor, advancing `offset` for regular files.
    pub fn read(self: *FileObject, buf: []u8) VfsError!usize {
        if ((self.flags & posix_abi.O_ACCMODE) == posix_abi.O_WRONLY) {
            return error.PermissionDenied;
        }
        if (self.vnode.kind == .directory) return error.IsADirectory;
        if (self.vnode.ops.read_stream) |read_stream|
            return read_stream(self.vnode, buf, self.stream_nonblocking.load(.monotonic));
        const read_fn = self.vnode.ops.read orelse return error.NotSupported;

        if (!self.vnode.hasByteOffsets()) return read_fn(self.vnode, 0, buf);
        self.cursor_lock.lock();
        defer self.cursor_lock.unlock();
        const n = try read_fn(self.vnode, self.offset, buf);
        self.offset += n;
        if (n != 0) notify.activity(self.vnode, event.IN_ACCESS);
        return n;
    }

    /// Positional reads bypass the open description's cursor. The filesystem
    /// serializes data access independently of descriptor traversal.
    pub fn readAt(self: *FileObject, offset: u64, buf: []u8) VfsError!usize {
        if (self.flags & posix_abi.O_ACCMODE == posix_abi.O_WRONLY) return error.PermissionDenied;
        if (self.vnode.kind == .directory) return error.IsADirectory;
        if (!self.vnode.hasByteOffsets()) return error.InvalidSeek;
        const read_fn = self.vnode.ops.read orelse return error.NotSupported;
        const n = try read_fn(self.vnode, offset, buf);
        if (n != 0) notify.activity(self.vnode, event.IN_ACCESS);
        return n;
    }

    /// Snapshot only the requested pages for MAP_PRIVATE. A null backing
    /// represents an entire range beyond EOF, where accesses raise SIGBUS.
    pub fn snapshot(self: *FileObject, offset: u64, length: usize) VfsError!?*mm_vmo.VmObject {
        const bytes: usize = @intCast(@min(self.stat().size -| offset, length));
        if (bytes == 0) return null;
        const vmo = mm_vmo.VmObject.createAnonymous(self.allocator, bytes) catch return error.OutOfMemory;
        errdefer vmo.release();
        var done: usize = 0;
        while (done < bytes) {
            const pa = vmo.pagePhys(done / mm_vmo.page_size).?;
            const in_page = done % mm_vmo.page_size;
            const n = @min(bytes - done, mm_vmo.page_size - in_page);
            const got = try self.readAt(offset + done, pa.toManyPtr(u8)[in_page..][0..n]);
            if (got == 0) return error.IoError;
            done += got;
        }
        return vmo;
    }

    /// Write from a kernel caller without a userspace file size limit.
    pub fn write(self: *FileObject, data: []const u8) VfsError!usize {
        return self.writeBounded(data, .{});
    }

    /// Options are scoped to this write and never change shared flags.
    pub const WriteOptions = struct {
        position: ?u64 = null,
        append: ?bool = null,
        ceiling: u64 = std.math.maxInt(u64),
    };

    /// An explicit position leaves the shared cursor intact. A Linux
    /// append description still writes at EOF for a positional write.
    pub fn writeBounded(self: *FileObject, data: []const u8, options: WriteOptions) VfsError!usize {
        const regular = self.vnode.hasByteOffsets();
        const position = options.position;
        if (position != null and !regular) return error.InvalidSeek;
        if (regular and position == null) self.cursor_lock.lock();
        defer if (regular and position == null) self.cursor_lock.unlock();
        return self.writeLocked(data, options);
    }

    fn writeLocked(self: *FileObject, data: []const u8, options: WriteOptions) VfsError!usize {
        const position = options.position;
        const ceiling = options.ceiling;
        if (self.flags & posix_abi.O_ACCMODE == posix_abi.O_RDONLY) return error.PermissionDenied;
        if (self.vnode.kind == .directory) return error.IsADirectory;
        if (self.vnode.ops.write_stream) |stream|
            return stream(self.vnode, data, self.stream_nonblocking.load(.monotonic));
        const write_fn = self.vnode.ops.write orelse return error.ReadOnlyFs;
        if (!self.vnode.hasByteOffsets()) return write_fn(self.vnode, 0, data);
        if (data.len == 0) return 0;
        if (options.append orelse (self.flags & posix_abi.O_APPEND != 0)) {
            const append = self.vnode.ops.append orelse return error.NotSupported;
            const result = try append(self.vnode, data, ceiling);
            if (position == null) self.offset = result.end;
            if (result.count != 0) notify.activity(self.vnode, event.IN_MODIFY);
            return result.count;
        }
        const offset = position orelse self.offset;
        const allowed = try vnode_mod.writePrefix(offset, data.len, ceiling);
        const n = try write_fn(self.vnode, offset, data[0..allowed]);
        if (position == null) self.offset += n;
        if (n != 0) notify.activity(self.vnode, event.IN_MODIFY);
        return n;
    }

    /// Explicit positions bypass the corresponding cursor. Only a range
    /// copy accepts two non-overlapping intervals in the same file.
    pub const Transfer = struct {
        input: ?u64 = null,
        output: ?u64 = null,
        requested: u64,
        ceiling: u64,
        range: bool = false,
    };

    /// Acquire at most one mutex per description in address order. Never
    /// wait for pipe space with a source cursor locked. A retry reselects
    /// both the starting position and the prefix from the current file.
    pub fn transferTo(self: *FileObject, dst: *FileObject, buf: []u8, op: Transfer) (VfsError || error{ InvalidArgument, FileOffsetOverflow })!usize {
        if (!self.vnode.hasByteOffsets()) return error.NotSupported;
        if (self.flags & posix_abi.O_ACCMODE == posix_abi.O_WRONLY) return error.PermissionDenied;
        const read_fn = self.vnode.ops.read orelse return error.NotSupported;
        const lock_src = op.input == null;
        const lock_dst = dst.vnode.hasByteOffsets() and op.output == null and !(self == dst and lock_src);
        const dst_first = lock_dst and @intFromPtr(dst) < @intFromPtr(self);
        if (dst_first) dst.cursor_lock.lock();
        defer if (dst_first) dst.cursor_lock.unlock();
        if (lock_src) self.cursor_lock.lock();
        defer if (lock_src) self.cursor_lock.unlock();
        if (lock_dst and !dst_first) dst.cursor_lock.lock();
        defer if (lock_dst and !dst_first) dst.cursor_lock.unlock();

        const start = op.input orelse self.offset;
        const same = self.vnode.ino == dst.vnode.ino;
        if (!op.range and same) return error.InvalidArgument;
        const count = if (op.range)
            try vnode_mod.copyLength(start, op.output orelse dst.offset, op.requested, self.stat().size, op.ceiling, same)
        else
            op.requested;
        if (count == 0) return 0;
        const n = try read_fn(self.vnode, start, buf[0..@min(buf.len, count)]);
        if (n == 0) return 0;
        const written = if (dst.vnode.kind == .fifo)
            try (dst.vnode.ops.offer orelse return error.NotSupported)(dst.vnode, buf[0..n], false)
        else
            try dst.writeLocked(buf[0..n], .{ .position = op.output, .ceiling = op.ceiling });
        if (lock_src) self.offset += written;
        if (written != 0) notify.activity(self.vnode, event.IN_ACCESS);
        return written;
    }

    /// Sample Linux status flags independently of descriptor-local CLOEXEC.
    pub fn statusFlags(self: *FileObject) u32 {
        const fixed = self.flags & (posix_abi.O_ACCMODE | posix_abi.O_APPEND | posix_abi.O_DIRECTORY);
        const enabled = if (self.nonblockingFlag()) |bit| bit.load(.monotonic) else self.flags & posix_abi.O_NONBLOCK != 0;
        return if (enabled) fixed | posix_abi.O_NONBLOCK else fixed;
    }

    /// Return the shared regular-file offset or directory cursor without
    /// changing it. Streams have no seek position or cursor dependency.
    pub fn cursorPosition(self: *FileObject) u64 {
        if (!self.vnode.hasByteOffsets() and self.vnode.kind != .directory) return 0;
        self.cursor_lock.lock();
        defer self.cursor_lock.unlock();
        return if (self.vnode.kind == .directory) self.dir_cursor else self.offset;
    }

    /// Repositions a regular file or restores a directory entry offset.
    pub fn seek(self: *FileObject, delta: i64, whence: u32) VfsError!u64 {
        if (!self.vnode.hasByteOffsets() and self.vnode.kind != .directory) {
            return error.InvalidSeek;
        }
        self.cursor_lock.lock();
        defer self.cursor_lock.unlock();
        if (self.vnode.kind == .directory) {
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
            posix_abi.SEEK_CUR => @intCast(self.offset),
            posix_abi.SEEK_END => @intCast(self.vnode.ops.stat(self.vnode).size),
            else => return error.InvalidSeek,
        };
        const target = std.math.add(i64, base, delta) catch return error.InvalidSeek;
        if (target < 0) return error.InvalidSeek;
        const next_off: u64 = @intCast(target);
        self.offset = next_off;
        return next_off;
    }

    /// Returns node metadata (`NodeStat`).
    pub fn stat(self: *const FileObject) NodeStat {
        return self.vnode.ops.stat(self.vnode);
    }

    /// Exports this file's contents as a retained `VmObject` for `mmap` and `file_as_vmo`.
    pub fn asVmo(self: *FileObject) VfsError!*mm_vmo.VmObject {
        if (!self.vnode.hasByteOffsets()) return error.NotSupported;
        if (self.flags & posix_abi.O_ACCMODE == posix_abi.O_WRONLY) return error.PermissionDenied;
        const vmo_fn = self.vnode.ops.asVmo orelse return error.NotSupported;
        return vmo_fn(self.vnode, self.allocator);
    }

    fn destroyFromHeader(hdr: *ob.ObjectHeader) void {
        const self: *FileObject = @fieldParentPtr("header", hdr);
        const alloc = self.allocator;
        {
            const guard = observer_lock.lock();
            defer observer_lock.unlock(guard);
            while (self.observers.first) |node| {
                const link: *Observer = @fieldParentPtr("node", node);
                link.closedLocked(link);
            }
        }
        if (self.vnode.kind == .file or self.vnode.kind == .directory)
            @import("../locks/advisory.zig").closeDescription(self.vnode.ino, self);
        const writable = self.flags & posix_abi.O_ACCMODE != posix_abi.O_RDONLY;
        notify.activity(self.vnode, if (writable) event.IN_CLOSE_WRITE else event.IN_CLOSE_NOWRITE);
        self.vnode.release();
        alloc.destroy(self);
    }
};
