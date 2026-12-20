//! Per-process POSIX File Descriptor Table (`FdTable`).
//!
//! Kept deliberately separate from the generation-tagged capability `HandleTable`
//! so POSIX processes get dense lowest-numbered descriptors (`0, 1, 2, ...`),
//! `dup`/`dup3`, and `O_CLOEXEC` semantics while native handles retain full
//! 11-bit ABA generation protection.
//!
//! Concurrency invariant: protected by a Rank-3 `IrqSpinLock` (`.object_handle`);
//! every `FileObject.release()` executes strictly outside the table lock.

const io_wait = @import("../../ke/sync/io_wait.zig");
const std = @import("std");
const spinlock = @import("../../ke/sync/spinlock.zig");
const vfs = @import("../vfs/mod.zig");

/// Maximum open POSIX file descriptors per process.
pub const max_fds: usize = 64;

/// Errors returned by `FdTable` operations.
pub const FdError = error{
    BadFd,
    TooManyOpenFiles,
    Busy,
};

const FdSlot = struct {
    file: ?*vfs.FileObject = null,
    reserved: bool = false,
    cloexec: bool = false,
};

/// Thread-safe per-process table mapping integer fds (`0..max_fds`) to retained `*vfs.FileObject`s.
pub const FdTable = struct {
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    slots: [max_fds]FdSlot = @splat(.{}),

    /// Initializes an empty `FdTable`.
    pub fn init() FdTable {
        return .{};
    }

    /// Allocates the lowest available fd >= `min_fd`, retaining `file` (+1 ref).
    pub fn allocFd(self: *FdTable, file: *vfs.FileObject, min_fd: u32, cloexec: bool) FdError!u32 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);

        var fd: usize = min_fd;
        while (fd < max_fds) : (fd += 1) {
            if (self.slots[fd].file == null and !self.slots[fd].reserved) {
                file.retain();
                self.slots[fd] = .{
                    .file = file,
                    .cloexec = cloexec,
                };
                return @intCast(fd);
            }
        }
        return error.TooManyOpenFiles;
    }

    /// Reserves the lowest free slot for blocking accept. Unpublished slots
    /// are invisible to lookups and fork, and cannot be overwritten by dup3.
    pub fn reserveFd(self: *FdTable) FdError!u32 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        for (&self.slots, 0..) |*slot, i| {
            if (slot.file != null or slot.reserved) continue;
            slot.reserved = true;
            return @intCast(i);
        }
        return error.TooManyOpenFiles;
    }

    /// Publishes a complete file description or cancels a failed reservation.
    pub fn finishReservation(self: *FdTable, fd: u32, file: ?*vfs.FileObject, cloexec: bool) void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        std.debug.assert(self.slots[fd].reserved);
        if (file) |f| f.retain();
        self.slots[fd] = .{ .file = file, .cloexec = file != null and cloexec };
    }

    /// Installs `file` (+1 ref) into exact slot `target_fd`, closing any previously installed file.
    pub fn installAt(self: *FdTable, target_fd: u32, file: *vfs.FileObject, cloexec: bool) FdError!u32 {
        if (target_fd >= max_fds) return error.BadFd;

        var replaced: ?*vfs.FileObject = null;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            if (self.slots[target_fd].reserved) return error.Busy;
            replaced = self.slots[target_fd].file;
            file.retain();
            self.slots[target_fd] = .{
                .file = file,
                .cloexec = cloexec,
            };
        }

        if (replaced) |old| {
            io_wait.notify(self);
            old.release();
        }
        return target_fd;
    }

    /// Duplicates `old_fd` into the lowest available slot >= `min_fd`.
    pub fn dup(self: *FdTable, old_fd: u32, min_fd: u32, cloexec: bool) FdError!u32 {
        const file = try self.getRetained(old_fd);
        defer file.release();
        return self.allocFd(file, min_fd, cloexec);
    }

    /// Duplicates `old_fd` onto `new_fd` (`dup3` semantics), returning `new_fd`.
    pub fn dup3(self: *FdTable, old_fd: u32, new_fd: u32, cloexec: bool) FdError!u32 {
        if (old_fd >= max_fds or new_fd >= max_fds) return error.BadFd;
        if (old_fd == new_fd) return error.BadFd;

        const file = try self.getRetained(old_fd);
        defer file.release();
        return self.installAt(new_fd, file, cloexec);
    }

    /// Looks up `fd` and returns a retained `*vfs.FileObject` (caller must call `.release()`).
    pub fn getRetained(self: *FdTable, fd: u32) FdError!*vfs.FileObject {
        if (fd >= max_fds) return error.BadFd;

        const guard = self.lock.lock();
        defer self.lock.unlock(guard);

        const file = self.slots[fd].file orelse return error.BadFd;
        file.retain();
        return file;
    }

    /// Read or change close-on-exec atomically, without touching other aliases.
    pub fn closeExecFlag(self: *FdTable, fd: u32, update: ?bool) FdError!bool {
        if (fd >= max_fds) return error.BadFd;
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        const slot = &self.slots[fd];
        if (slot.file == null) return error.BadFd;
        if (update) |value| slot.cloexec = value;
        return slot.cloexec;
    }

    /// Closes `fd` and releases its `FileObject` reference outside the table lock.
    pub fn close(self: *FdTable, fd: u32) FdError!void {
        if (fd >= max_fds) return error.BadFd;

        var to_release: ?*vfs.FileObject = null;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            to_release = self.slots[fd].file orelse return error.BadFd;
            self.slots[fd] = .{};
        }
        io_wait.notify(self);
        to_release.?.release();
    }

    /// Closes all file descriptors marked with `O_CLOEXEC` during `execve`.
    pub fn closeOnExec(self: *FdTable) void {
        var to_release: [max_fds]?*vfs.FileObject = @splat(null);
        var count: usize = 0;

        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            for (&self.slots) |*slot| {
                if (slot.file != null and slot.cloexec) {
                    to_release[count] = slot.file;
                    count += 1;
                    slot.* = .{};
                }
            }
        }

        if (count > 0) io_wait.notify(self);
        for (to_release[0..count]) |maybe_f| {
            if (maybe_f) |f| f.release();
        }
    }

    /// Clones every open descriptor from `parent` (retaining each `FileObject`) for `fork`.
    pub fn cloneFrom(self: *FdTable, parent: *FdTable) void {
        var snapshot: [max_fds]FdSlot = @splat(.{});
        {
            const guard = parent.lock.lock();
            defer parent.lock.unlock(guard);
            for (parent.slots, 0..) |slot, i| {
                if (slot.file) |f| {
                    f.retain();
                    snapshot[i] = slot;
                }
            }
        }

        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        self.slots = snapshot;
    }

    /// Closes and releases every open file descriptor on process termination.
    pub fn closeAll(self: *FdTable) void {
        var snapshot: [max_fds]?*vfs.FileObject = @splat(null);
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            for (&self.slots, 0..) |*slot, i| {
                snapshot[i] = slot.file;
                slot.* = .{};
            }
        }
        io_wait.notify(self);
        for (snapshot) |maybe_f| {
            if (maybe_f) |f| f.release();
        }
    }
};
