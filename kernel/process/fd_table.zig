//! Per-process POSIX File Descriptor Table (`FdTable`).
//!
//! Kept deliberately separate from the generation-tagged capability `HandleTable`
//! so POSIX processes get dense lowest-numbered descriptors (`0, 1, 2, ...`),
//! `dup`/`dup3`, and `O_CLOEXEC` semantics while native handles retain full
//! 11-bit ABA generation protection.
//!
//! Concurrency invariant: protected by a Rank-3 `IrqSpinLock` (`.object_handle`);
//! every `FileObject.release()` executes strictly outside the table lock.

const io_wait = @import("../core/sched/io_wait.zig");
const std = @import("std");
const spinlock = @import("../core/sync/spinlock.zig");
const vfs = @import("../fs/vfs/mod.zig");
const advisory = @import("../fs/locks/advisory.zig");

/// Maximum open POSIX file descriptors per process.
pub const max_fds: usize = 64;

/// Decode a full-width register value before indexing the descriptor table.
/// Lower resource limits apply only when allocating a new slot.
pub fn fromRaw(raw: u64) ?u32 {
    return if (raw < max_fds) @intCast(raw) else null;
}

test "descriptor arguments reject negative and wide aliases before narrowing" {
    const t = std.testing;
    try t.expectEqual(0, fromRaw(0).?);
    try t.expectEqual(max_fds - 1, fromRaw(max_fds - 1).?);
    try t.expect(fromRaw(max_fds) == null);
    try t.expect(fromRaw(1 << 32) == null);
    try t.expect(fromRaw(std.math.maxInt(u64)) == null);
}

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

/// The caller owns one reference. The close-on-exec flag was sampled
/// in the same transaction as the file, even during concurrent dup3.
pub const Descriptor = struct {
    file: *vfs.FileObject,
    cloexec: bool,
};

/// Thread-safe per-process table mapping integer fds (`0..max_fds`) to retained `*vfs.FileObject`s.
pub const FdTable = struct {
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    slots: [max_fds]FdSlot = @splat(.{}),
    // A lower ceiling affects only future allocations. Existing entries
    // and in-flight reservations retain their numbers.
    limit: @import("limit_state.zig").Setting = .capped(max_fds),

    /// Initializes an empty `FdTable`.
    pub fn init() FdTable {
        return .{};
    }

    /// Allocates the lowest available fd >= `min_fd`, retaining `file` (+1 ref).
    pub fn allocFd(self: *FdTable, file: *vfs.FileObject, min_fd: u32, cloexec: bool) FdError!u32 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);

        const ceiling = self.limit.current();
        var fd: usize = min_fd;
        while (fd < ceiling) : (fd += 1) {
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

    /// Reserve as many low-numbered slots as fit. Fork and lookup skip these
    /// entries until a single commit publishes the whole group.
    pub fn reserveMany(self: *FdTable, numbers: []u32) usize {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        var count: usize = 0;
        const ceiling = self.limit.current();
        for (self.slots[0..ceiling], 0..) |*slot, i| {
            if (count == numbers.len) break;
            if (slot.file != null or slot.reserved) continue;
            slot.reserved = true;
            numbers[count] = @intCast(i);
            count += 1;
        }
        return count;
    }

    /// Complete a successful user copy or cancel all slots on failure.
    /// Each caller retains ownership of its input file references.
    pub fn finishMany(self: *FdTable, numbers: []const u32, files: ?[]const *vfs.FileObject, cloexec: bool) void {
        if (numbers.len == 0) return;
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (files) |list| std.debug.assert(list.len == numbers.len);
        for (numbers, 0..) |number, i| {
            const slot = &self.slots[number];
            std.debug.assert(slot.reserved and slot.file == null);
            if (files) |list| {
                list[i].retain();
                slot.* = .{ .file = list[i], .cloexec = cloexec };
            } else slot.* = .{};
        }
    }

    /// Reserve one slot without consuming an incoming connection on failure.
    pub fn reserveFd(self: *FdTable) FdError!u32 {
        var number: [1]u32 = undefined;
        if (self.reserveMany(&number) != 1) return error.TooManyOpenFiles;
        return number[0];
    }

    /// Publish a new file description or cancel a failed reservation.
    pub fn finishReservation(self: *FdTable, fd: u32, file: ?*vfs.FileObject, cloexec: bool) void {
        self.finishMany(&.{fd}, if (file) |f| &.{f} else null, cloexec);
    }

    /// Snapshot a rights list at one instant, retaining nothing on failure.
    pub fn retainMany(self: *FdTable, numbers: []const u32, files: []*vfs.FileObject) FdError!void {
        std.debug.assert(numbers.len == files.len);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        for (numbers, files) |fd, *file| {
            if (fd >= max_fds) return error.BadFd;
            file.* = self.slots[fd].file orelse return error.BadFd;
        }
        for (files) |file| file.retain();
    }

    /// Installs `file` (+1 ref) into exact slot `target_fd`, closing any previously installed file.
    pub fn installAt(self: *FdTable, target_fd: u32, file: *vfs.FileObject, cloexec: bool) FdError!u32 {
        var replaced: ?*vfs.FileObject = null;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            if (target_fd >= self.limit.current()) return error.BadFd;
            if (self.slots[target_fd].reserved) return error.Busy;
            replaced = self.slots[target_fd].file;
            if (replaced) |old| self.dropLocks(old);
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
        return (try self.inspect(fd)).file;
    }

    /// Pin the current description and its per-descriptor flags together.
    pub fn inspect(self: *FdTable, fd: u32) FdError!Descriptor {
        if (fd >= max_fds) return error.BadFd;
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        const slot = &self.slots[fd];
        const file = slot.file orelse return error.BadFd;
        file.retain();
        return .{ .file = file, .cloexec = slot.cloexec };
    }

    /// Enumerate published slots only. No references outlive this sample.
    pub fn listNumbers(self: *FdTable, result: *[max_fds]u32) usize {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        var n: usize = 0;
        for (&self.slots, 0..) |*slot, i| {
            if (slot.file == null) continue;
            result[n] = @intCast(i);
            n += 1;
        }
        return n;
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

    // Closing any descriptor for the inode releases traditional locks,
    // including dup3 replacement and close-on-exec. The table lock also
    // orders those transitions against the final F_SETLKW validity check.
    fn dropLocks(self: *FdTable, file: *vfs.FileObject) void {
        if (file.vnode.kind == .file or file.vnode.kind == .directory)
            advisory.closeSlot(file.vnode.ino, self);
    }

    /// Commit a process-owned record lock only if the fd still names the
    /// retained description. Waiting occurs after releasing both locks.
    pub fn lockRecord(self: *FdTable, fd: u32, file: *vfs.FileObject, request: advisory.Record, token: ?usize) (FdError || advisory.Error)!bool {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        if (fd >= max_fds or self.slots[fd].file != file) return error.BadFd;
        return advisory.attempt(request, token);
    }

    /// Closes `fd` and releases its `FileObject` reference outside the table lock.
    pub fn close(self: *FdTable, fd: u32) FdError!void {
        if (fd >= max_fds) return error.BadFd;

        var to_release: ?*vfs.FileObject = null;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            to_release = self.slots[fd].file orelse return error.BadFd;
            self.dropLocks(to_release.?);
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
                    self.dropLocks(slot.file.?);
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
                if (slot.file) |f| self.dropLocks(f);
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
