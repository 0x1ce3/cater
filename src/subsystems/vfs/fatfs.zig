//! Layer 3 VFS adapter for the FAT32 data disk. One sleepable mutex protects
//! the volume and its queue. File vnodes retain the root. Their destructors
//! only drop references and never issue I/O or acquire a sleepable lock.

const std = @import("std");
const fat = @import("fat32.zig");
const block = @import("../../drivers/block/device.zig");
const Mutex = @import("../../ke/sync/mutex.zig").Mutex;
const vnode = @import("vnode.zig");
const Vnode = vnode.Vnode;
const Error = vnode.VfsError;
const Count = std.atomic.Value(u32);

const Root = struct {
    node: Vnode,
    volume: *fat.Volume,
    lock: Mutex = .{},
    inos: [fat.slots]u64 = undefined,
    handles: [fat.slots]Count = @splat(.init(0)),

    const ops = vnode.VnodeOps{
        .lookup = lookup,
        .readdir = readdir,
        .create = create,
        .unlink = unlink,
        .stat = stat,
        .destroy = destroy,
    };

    fn lookup(node: *Vnode, name: []const u8) Error!*Vnode {
        const self: *Root = @fieldParentPtr("node", node);
        return self.open(name, false);
    }

    fn create(node: *Vnode, name: []const u8, _: u32) Error!*Vnode {
        const self: *Root = @fieldParentPtr("node", node);
        return self.open(name, true);
    }

    fn open(self: *Root, name: []const u8, creating: bool) Error!*Vnode {
        const allocator = self.volume.allocator;
        const file = try allocator.create(File);
        errdefer allocator.destroy(file);
        self.lock.lock();
        defer self.lock.unlock();
        const slot = if (creating) try self.volume.create(name) else try self.volume.lookup(name);
        file.* = .{ .root = self, .slot = slot, .node = Vnode.init(.file, 0o644, &File.ops) };
        if (creating) self.inos[slot] = file.node.ino;
        file.node.ino = self.inos[slot];
        self.node.retain();
        _ = self.handles[slot].fetchAdd(1, .monotonic);
        return &file.node;
    }

    fn readdir(node: *Vnode, index: usize) Error!?vnode.DirEntry {
        const self: *Root = @fieldParentPtr("node", node);
        self.lock.lock();
        defer self.lock.unlock();
        if (self.volume.failed) return error.IoError;
        var live: usize = 0;
        for (0..fat.slots) |i| {
            var buf: [12]u8 = undefined;
            const name = self.volume.nameAt(i, &buf) orelse continue;
            if (live == index) return vnode.DirEntry.init(self.inos[i], .file, name);
            live += 1;
        }
        return null;
    }

    fn unlink(node: *Vnode, name: []const u8, is_dir: bool) Error!void {
        const self: *Root = @fieldParentPtr("node", node);
        self.lock.lock();
        defer self.lock.unlock();
        if (is_dir) return error.NotADirectory;
        const slot = try self.volume.lookup(name);
        // An open descriptor must never follow a reused directory slot.
        if (self.handles[slot].load(.acquire) != 0) return error.Busy;
        try self.volume.clear(slot, true);
    }

    fn stat(node: *Vnode) vnode.NodeStat {
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
    }

    fn destroy(node: *Vnode) void {
        const self: *Root = @fieldParentPtr("node", node);
        const allocator = self.volume.allocator;
        self.volume.deinit();
        allocator.destroy(self);
    }
};

const File = struct {
    node: Vnode,
    root: *Root,
    slot: usize,

    const ops = vnode.VnodeOps{
        .read = read,
        .write = write,
        .append = append,
        .truncate = truncate,
        .stat = stat,
        .destroy = destroy,
    };

    fn read(node: *Vnode, offset: u64, dst: []u8) Error!usize {
        const self: *File = @fieldParentPtr("node", node);
        self.root.lock.lock();
        defer self.root.lock.unlock();
        return self.root.volume.read(self.slot, offset, dst);
    }

    fn write(node: *Vnode, offset: u64, src: []const u8) Error!usize {
        const self: *File = @fieldParentPtr("node", node);
        self.root.lock.lock();
        defer self.root.lock.unlock();
        return self.root.volume.write(self.slot, offset, src);
    }

    fn append(node: *Vnode, src: []const u8) Error!u64 {
        const self: *File = @fieldParentPtr("node", node);
        self.root.lock.lock();
        defer self.root.lock.unlock();
        const vol = self.root.volume;
        const offset = vol.size(self.slot);
        const n = try vol.write(self.slot, offset, src);
        return offset + n;
    }

    fn truncate(node: *Vnode, new_size: u64) Error!void {
        if (new_size != 0) return error.NotSupported;
        const self: *File = @fieldParentPtr("node", node);
        self.root.lock.lock();
        defer self.root.lock.unlock();
        try self.root.volume.clear(self.slot, false);
    }

    fn stat(node: *Vnode) vnode.NodeStat {
        const self: *File = @fieldParentPtr("node", node);
        self.root.lock.lock();
        defer self.root.lock.unlock();
        return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = self.root.volume.size(self.slot) };
    }

    fn destroy(node: *Vnode) void {
        const self: *File = @fieldParentPtr("node", node);
        const root = self.root;
        _ = root.handles[self.slot].fetchSub(1, .release);
        root.volume.allocator.destroy(self);
        root.node.release();
    }
};

/// Transfers exclusive use of a validated data disk to a new root vnode.
pub fn mount(allocator: std.mem.Allocator, disk: block.Device) Error!*Vnode {
    const root = try allocator.create(Root);
    errdefer allocator.destroy(root);
    root.* = .{ .node = Vnode.init(.directory, 0o755, &Root.ops), .volume = try fat.Volume.mount(allocator, disk) };
    for (&root.inos) |*ino| ino.* = vnode.allocIno();
    return &root.node;
}
