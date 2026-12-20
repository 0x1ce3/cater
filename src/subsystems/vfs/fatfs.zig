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
const mm = @import("../../mm/vmo.zig");
const Cache = struct {
    link: std.DoublyLinkedList.Node = .{},
    record: *fat.Record,
    pages: vnode.FilePages,

    fn release(pages: *vnode.FilePages) void {
        const cache: *Cache = @fieldParentPtr("pages", pages);
        const owner = pages.owner;
        const fs = Node.from(owner).fs;
        fs.lock.lock();
        if (pages.refs.fetchSub(1, .acq_rel) != 1) {
            fs.lock.unlock();
            return;
        }
        fs.mappings.remove(&cache.link);
        fs.lock.unlock();
        pages.vmo.release();
        fs.volume.allocator.destroy(cache);
        owner.release();
    }
};

const Mount = struct {
    root: Node,
    volume: *fat.Volume,
    lock: Mutex = .{},
    mappings: std.DoublyLinkedList = .{},
    // Both buffers are protected by the volume mutex. Freeze each page
    // before checksumming it so concurrent user stores cannot tear the log.
    scratch: [mm.page_size]u8 = undefined,
    saved: [mm.page_size]u8 = undefined,

    fn find(self: *Mount, record: *fat.Record) ?*Cache {
        var cursor = self.mappings.first;
        while (cursor) |link| : (cursor = link.next) {
            const cache: *Cache = @fieldParentPtr("link", link);
            if (cache.record == record) return cache;
        }
        return null;
    }
};

const Node = struct {
    vnode: Vnode,
    fs: *Mount,
    record: ?*fat.Record,

    const dir_ops = vnode.VnodeOps{
        .lookup = lookup,
        .parent = parent,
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
        .asVmo = snapshot,
        .share = share,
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
        return fsNode(fs, child, record);
    }

    fn parent(node: *Vnode, entry: ?*vnode.DirEntry) Error!*Vnode {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (fs.volume.failed) return error.IoError;
        const record = self.record orelse return error.NotFound;
        if (entry) |out| out.* = vnode.DirEntry.init(node.ino, .directory, record.name);
        if (record.parent.owner) |owner| return fsNode(fs, try fs.volume.allocator.create(Node), owner);
        fs.root.vnode.retain();
        return &fs.root.vnode;
    }

    fn fsNode(fs: *Mount, child: *Node, record: *fat.Record) *Vnode {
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
        _ = vnode.move_generation.fetchAdd(1, .release);
    }

    fn sync(node: *Vnode, offset: u64, length: u64) Error!void {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (self.record) |record| {
            if (fs.find(record)) |cache| {
                const end = @min(record.size(), offset +| length);
                var pos = offset;
                while (pos < end) {
                    const n = @min(end - pos, fs.scratch.len);
                    const bytes = fs.scratch[0..n];
                    cache.pages.vmo.readBytes(pos, bytes) catch unreachable;
                    if (try fs.volume.read(record, pos, fs.saved[0..n]) != n) return error.IoError;
                    if (!std.mem.eql(u8, bytes, fs.saved[0..n])) _ = try fs.volume.write(record, pos, bytes);
                    pos += n;
                }
            }
        }
        try fs.volume.sync();
    }

    fn readLocked(self: *Node, offset: u64, dst: []u8) Error!usize {
        if (self.fs.volume.failed) return error.IoError;
        const record = self.record.?;
        if (self.fs.find(record)) |cache| {
            const n = @min(dst.len, record.size() -| offset);
            if (n > 0) cache.pages.vmo.readBytes(offset, dst[0..n]) catch unreachable;
            return n;
        }
        return self.fs.volume.read(record, offset, dst);
    }

    fn read(node: *Vnode, offset: u64, dst: []u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.readLocked(offset, dst);
    }

    fn copyLocked(self: *Node, allocator: std.mem.Allocator) Error!*mm.VmObject {
        const size = self.record.?.size();
        if (size == 0) return error.InvalidPath;
        const vmo = mm.VmObject.createAnonymous(allocator, size) catch return error.OutOfMemory;
        errdefer vmo.release();
        var pos: usize = 0;
        while (pos < size) {
            const bytes = self.fs.scratch[0..@min(size - pos, mm.page_size)];
            if (try self.readLocked(pos, bytes) != bytes.len) return error.IoError;
            vmo.writeBytes(pos, bytes) catch unreachable;
            pos += bytes.len;
        }
        return vmo;
    }

    fn snapshot(node: *Vnode, allocator: std.mem.Allocator) Error!*mm.VmObject {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.copyLocked(allocator);
    }

    fn share(node: *Vnode) Error!*vnode.FilePages {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (fs.volume.failed) return error.IoError;
        if (fs.find(self.record.?)) |cache| {
            cache.pages.retain();
            return &cache.pages;
        }
        const allocator = fs.volume.allocator;
        const cache = try allocator.create(Cache);
        errdefer allocator.destroy(cache);
        cache.* = .{
            .record = self.record.?,
            .pages = .{ .owner = node, .vmo = try self.copyLocked(allocator), .release = Cache.release },
        };
        node.retain();
        fs.mappings.append(&cache.link);
        return &cache.pages;
    }

    fn write(node: *Vnode, offset: u64, src: []const u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const record = self.record.?;
        const mapped = self.fs.find(record);
        if (mapped != null and src.len > record.size() -| offset) return error.Busy;
        const n = try self.fs.volume.write(record, offset, src);
        if (mapped) |cache| {
            if (n > 0) cache.pages.vmo.writeBytes(offset, src[0..n]) catch unreachable;
        }
        return n;
    }

    fn append(node: *Vnode, src: []const u8) Error!u64 {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        if (src.len != 0 and self.fs.find(self.record.?) != null) return error.Busy;
        const offset = self.record.?.size();
        const n = try self.fs.volume.write(self.record.?, offset, src);
        return offset + n;
    }

    fn truncate(node: *Vnode, new_size: u64) Error!void {
        if (new_size != 0) return error.NotSupported;
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        if (self.fs.find(self.record.?) != null) return error.Busy;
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
    if (fs.volume.recovery != .clean) {
        @import("../../ke/log.zig").info(.vfs, "FAT32 recovery completed ({s})", .{@tagName(fs.volume.recovery)});
    }
    return &fs.root.vnode;
}
