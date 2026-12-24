//! Layer 3 VFS mount for removable read-only media. The mount owns one
//! queue and its reader. Child vnodes retain the root, and no I/O or memory
//! allocation is performed while holding a spinlock.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Mutex = @import("../../core/sched/mutex.zig").Mutex;
const mm = @import("../../memory/vmo.zig");
const Reader = @import("reader.zig");
const vnode = @import("../vfs/vnode.zig");
const Vnode = vnode.Vnode;
const Error = vnode.VfsError;
const Allocator = std.mem.Allocator;

/// Identify an import volume without probing writable devices.
pub const detect = Reader.detect;

const Mount = struct {
    root: Node,
    reader: *Reader,
    lock: Mutex = .{},
    scratch: [mm.page_size]u8 = undefined,

    fn node(self: *Mount, record: *Reader.Record) Error!*Vnode {
        if (record.parent == null) {
            self.root.v.retain();
            return &self.root.v;
        }
        const child = try self.reader.allocator.create(Node);
        child.* = Node.init(self, record);
        self.root.v.retain();
        return &child.v;
    }
};

const Node = struct {
    v: Vnode,
    fs: *Mount,
    record: *Reader.Record,

    const dir_ops: vnode.VnodeOps = .{
        .lookup = lookup,
        .parent = parent,
        .readdir = readdir,
        .stat = stat,
        .destroy = destroy,
        .owner_access = true,
    };

    const file_ops: vnode.VnodeOps = .{
        .read = read,
        .parent = parent,
        .asVmo = snapshot,
        .stat = stat,
        .destroy = destroy,
        .owner_access = true,
    };

    fn init(fs: *Mount, record: *Reader.Record) Node {
        const dir = record.kind == .directory;
        var v = Vnode.init(record.kind, if (dir) 0o555 else 0o444, if (dir) &dir_ops else &file_ops);
        v.ino = record.ino;
        return .{ .v = v, .fs = fs, .record = record };
    }

    fn from(v: *Vnode) *Node {
        return @fieldParentPtr("v", v);
    }

    fn stat(v: *Vnode) vnode.NodeStat {
        return .{ .ino = v.ino, .kind = v.kind, .mode = v.mode, .size = from(v).record.size() };
    }

    fn parent(v: *Vnode, out: ?*vnode.DirEntry) Error!*Vnode {
        const self = from(v);
        const dir = self.record.parent orelse return error.NotFound;
        if (out) |entry| entry.* = vnode.DirEntry.init(v.ino, v.kind, self.record.name);
        return self.fs.node(dir);
    }

    fn lookup(v: *Vnode, name: []const u8) Error!*Vnode {
        const self = from(v);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.fs.node(try self.fs.reader.lookup(self.record, name));
    }

    fn readdir(v: *Vnode, index: usize) Error!?vnode.DirEntry {
        const self = from(v);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const entries = try self.fs.reader.children(self.record);
        if (index >= entries.len) return null;
        const child = &entries[index];
        return vnode.DirEntry.init(child.ino, child.kind, child.name);
    }

    fn read(v: *Vnode, offset: u64, bytes: []u8) Error!usize {
        const self = from(v);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.fs.reader.read(self.record, offset, bytes);
    }

    fn snapshot(v: *Vnode, allocator: Allocator) Error!*mm.VmObject {
        const self = from(v);
        const size = self.record.size();
        if (size == 0) return error.InvalidPath;
        const vmo = mm.VmObject.createAnonymous(allocator, size) catch return error.OutOfMemory;
        errdefer vmo.release();
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        var pos: usize = 0;
        while (pos < size) {
            const chunk = self.fs.scratch[0..@min(mm.page_size, size - pos)];
            if (try self.fs.reader.read(self.record, pos, chunk) != chunk.len) return error.IoError;
            vmo.writeBytes(pos, chunk) catch return error.OutOfMemory;
            pos += chunk.len;
        }
        return vmo;
    }

    fn destroy(v: *Vnode) void {
        const self = from(v);
        const fs = self.fs;
        const allocator = fs.reader.allocator;
        if (self == &fs.root) {
            fs.reader.close();
            allocator.destroy(fs);
        } else {
            allocator.destroy(self);
            fs.root.v.release();
        }
    }
};

/// Publish only after the library has validated the volume and root directory.
pub fn mount(allocator: Allocator, disk: block.Device, family: Reader.Family) Error!*Vnode {
    const fs = try allocator.create(Mount);
    errdefer allocator.destroy(fs);
    const reader = try Reader.open(allocator, disk, family);
    fs.* = .{ .root = Node.init(fs, &reader.root), .reader = reader };
    return &fs.root.v;
}
