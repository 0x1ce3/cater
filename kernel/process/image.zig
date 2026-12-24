//! Layer 3 process image ownership. Address space and file ranges travel
//! together. The last live owner flushes files in thread context, but the
//! page table survives until every departing thread has switched away.

const std = @import("std");
const mm = @import("../memory/address_space.zig");
const FileMappings = @import("file_mappings.zig").FileMappings;
const Atomic = std.atomic.Value(u32);
const Vnode = @import("../fs/vfs/vnode.zig").Vnode;

/// Immutable exec metadata shared by forked images. The executable
/// remains identifiable across renames without pinning an open cursor.
pub const Program = struct {
    refs: Atomic = .init(1),
    executable: *Vnode,
    command: []const u8,

    fn create(allocator: std.mem.Allocator, node: *Vnode, argv: []const []const u8) !*Program {
        const program = try allocator.create(Program);
        errdefer allocator.destroy(program);
        var size: usize = 0;
        for (argv) |arg| size += arg.len + 1;
        const bytes = try allocator.alloc(u8, size);
        var cursor: usize = 0;
        for (argv) |arg| {
            @memcpy(bytes[cursor..][0..arg.len], arg);
            cursor += arg.len;
            bytes[cursor] = 0;
            cursor += 1;
        }
        node.retain();
        program.* = .{ .executable = node, .command = bytes };
        return program;
    }

    fn release(self: *Program, allocator: std.mem.Allocator) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.executable.release();
        allocator.free(self.command);
        allocator.destroy(self);
    }
};

/// One process holds one live reference regardless of its thread count.
/// A zombie retains only its root reference through the scheduler barrier.
pub const Image = struct {
    space: *mm.AddressSpace,
    files: FileMappings = .{},
    program: ?*Program = null,
    live: Atomic = .init(1),
    roots: Atomic = .init(1),

    /// Allocate an empty image for a new process or a prospective exec.
    pub fn create(allocator: std.mem.Allocator) !*Image {
        const image = try allocator.create(Image);
        errdefer allocator.destroy(image);
        image.* = .{ .space = try mm.AddressSpace.create(allocator) };
        return image;
    }

    /// Attach a complete argument vector before publishing an image.
    pub fn setProgram(self: *Image, executable: *Vnode, argv: []const []const u8) !void {
        std.debug.assert(self.program == null);
        self.program = try Program.create(self.space.allocator, executable, argv);
    }

    /// Snapshot the ranges and page table at one mapping transaction.
    pub fn fork(self: *Image) !*Image {
        const allocator = self.space.allocator;
        const image = try allocator.create(Image);
        errdefer allocator.destroy(image);
        self.space.mapping_mutex.lock();
        defer self.space.mapping_mutex.unlock();
        image.* = .{ .space = try self.space.cloneCow() };
        errdefer image.space.destroy();
        try image.files.clone(allocator, &self.files);
        if (self.program) |program| {
            _ = program.refs.fetchAdd(1, .monotonic);
            image.program = program;
        }
        return image;
    }

    /// Pin the root for an observer while the lifecycle lock still
    /// protects the owner's reference. Observers never delay writeback.
    pub fn retainRoot(self: *Image) *Image {
        _ = self.roots.fetchAdd(1, .monotonic);
        return self;
    }

    /// The caller still owns a live process. Enable remote shootdowns
    /// before publishing the first thread in a second process.
    pub fn share(self: *Image) *Image {
        self.space.shareRoot();
        _ = self.live.fetchAdd(1, .monotonic);
        return self.retainRoot();
    }

    /// Roll back an unpublished process or failed exec without writeback.
    pub fn discard(self: *Image) void {
        if (self.live.fetchSub(1, .acq_rel) == 1) self.files.clear(self.space);
        self.release();
    }

    /// Called after all sibling tasks have drained and before the final
    /// task publishes a zombie or switches into its replacement image.
    pub fn leave(self: *Image) void {
        if (self.live.fetchSub(1, .acq_rel) == 1) self.files.finish(self.space);
    }

    /// Drop the root only after deactivation or the last on_cpu barrier.
    pub fn release(self: *Image) void {
        if (self.roots.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.live.load(.monotonic) == 0);
        const allocator = self.space.allocator;
        if (self.program) |program| program.release(allocator);
        self.space.destroy();
        allocator.destroy(self);
    }
};
