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
const Mount = struct {
    root: Node,
    volume: *fat.Volume,
    lock: Mutex = .{},
};

const Node = struct {
    vnode: Vnode,
    fs: *Mount,
    record: ?*fat.Record,

    const dir_ops = vnode.VnodeOps{
        .lookup = lookup,
        .readdir = readdir,
        .create = create,
        .mkdir = mkdir,
        .unlink = unlink,
        .rename = rename,
        .sync = sync,
        .stat = stat,
        .destroy = destroy,
    };

    const file_ops = vnode.VnodeOps{
        .read = read,
        .write = write,
        .append = append,
        .truncate = truncate,
        .sync = sync,
        .stat = stat,
        .destroy = destroy,
    };

    fn from(node: *Vnode) *Node {
        return @fieldParentPtr("vnode", node);
    }

    fn directory(self: *Node) *fat.Directory {
        return if (self.record) |record| record.subdir.? else self.fs.volume.root;
    }

    fn lookup(dir: *Vnode, name: []const u8) Error!*Vnode {
        return from(dir).open(name, .lookup);
    }

    fn create(dir: *Vnode, name: []const u8, _: u32) Error!*Vnode {
        return from(dir).open(name, .file);
    }

    fn mkdir(dir: *Vnode, name: []const u8, _: u32) Error!*Vnode {
        return from(dir).open(name, .directory);
    }

    fn open(self: *Node, name: []const u8, op: enum { lookup, file, directory }) Error!*Vnode {
        const fs = self.fs;
        const allocator = fs.volume.allocator;
        const child = try allocator.create(Node);
        errdefer allocator.destroy(child);
        fs.lock.lock();
        defer fs.lock.unlock();
        const dir = self.directory();
        const record = switch (op) {
            .lookup => try fs.volume.lookup(dir, name),
            .file, .directory => try fs.volume.create(dir, name, op == .directory),
        };
        child.* = .{
            .fs = fs,
            .record = record,
            .vnode = if (record.subdir != null)
                Vnode.init(.directory, 0o755, &dir_ops)
            else
                Vnode.init(.file, 0o644, &file_ops),
        };
        child.vnode.ino = record.ino;
        fs.root.vnode.retain();
        _ = record.handles.fetchAdd(1, .monotonic);
        return &child.vnode;
    }

    fn readdir(node: *Vnode, index: usize) Error!?vnode.DirEntry {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        if (self.fs.volume.failed) return error.IoError;
        const records = self.directory().records.items;
        if (index >= records.len) return null;
        const record = records[index];
        return vnode.DirEntry.init(record.ino, if (record.subdir != null) .directory else .file, record.name);
    }

    fn unlink(node: *Vnode, name: []const u8, is_dir: bool) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        try self.fs.volume.unlink(self.directory(), name, is_dir);
    }

    fn rename(src: *Vnode, old: []const u8, dest: *Vnode, name: []const u8, exclusive: bool) Error!void {
        const a = from(src);
        const b = from(dest);
        if (a.fs != b.fs) return error.CrossDevice;
        a.fs.lock.lock();
        defer a.fs.lock.unlock();
        try a.fs.volume.rename(a.directory(), old, b.directory(), name, exclusive);
    }

    fn sync(node: *Vnode, _: u64, _: u64) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        try self.fs.volume.sync();
    }

    fn read(node: *Vnode, offset: u64, dst: []u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.fs.volume.read(self.record.?, offset, dst);
    }

    fn write(node: *Vnode, offset: u64, src: []const u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.fs.volume.write(self.record.?, offset, src);
    }

    fn append(node: *Vnode, src: []const u8) Error!u64 {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const offset = self.record.?.size();
        const n = try self.fs.volume.write(self.record.?, offset, src);
        return offset + n;
    }

    fn truncate(node: *Vnode, new_size: u64) Error!void {
        if (new_size != 0) return error.NotSupported;
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        try self.fs.volume.truncate(self.record.?);
    }

    fn stat(node: *Vnode) vnode.NodeStat {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return .{
            .ino = node.ino,
            .kind = node.kind,
            .mode = node.mode,
            .size = if (self.record) |record| record.size() else 0,
        };
    }

    fn destroy(node: *Vnode) void {
        const self = from(node);
        const fs = self.fs;
        const allocator = fs.volume.allocator;
        if (self.record) |record| {
            // Unlink may reclaim the record immediately after this decrement.
            _ = record.handles.fetchSub(1, .release);
            allocator.destroy(self);
            fs.root.vnode.release();
        } else {
            fs.volume.deinit();
            allocator.destroy(fs);
        }
    }
};

/// Transfers exclusive use of a validated data disk to a new root vnode.
pub fn mount(allocator: std.mem.Allocator, disk: block.Device) Error!*Vnode {
    const fs = try allocator.create(Mount);
    errdefer allocator.destroy(fs);
    fs.* = .{
        .root = .{ .vnode = Vnode.init(.directory, 0o755, &Node.dir_ops), .fs = fs, .record = null },
        .volume = try fat.Volume.mount(allocator, disk),
    };
    return &fs.root.vnode;
}
