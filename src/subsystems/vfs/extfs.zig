//! Layer 3 VFS adapter for lwext4. One sleepable mutex serializes all
//! volume operations and cached metadata. A linked inode owns one cache
//! reference. A detached open file survives in RAM until its final close.
//! A vnode destructor never waits for a disk operation.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Mutex = @import("../../ke/sync/mutex.zig").Mutex;
const ext = @import("lwext4.zig");
const v = @import("vnode.zig");
const mm = @import("../../mm/vmo.zig");
const notify = @import("notify.zig");
const events = @import("../../abi/inotify.zig");
const times = @import("timestamps.zig");
const Vnode = v.Vnode;
const Error = v.VfsError;

fn translate(err: ext.Error) Error {
    return switch (err) {
        error.InvalidVolume => error.IoError,
        error.UnsupportedFormat => error.NotSupported,
        else => |e| e,
    };
}

fn seconds(stamp: times.Stamp) u32 {
    return @intCast(std.math.clamp(stamp.sec, 0, std.math.maxInt(i32)));
}

fn clock() u32 {
    return seconds(v.now());
}

const Mount = struct {
    lock: Mutex = .{},
    volume: *ext.Volume,
    nodes: []?*Node,

    fn finish(self: *Mount) void {
        self.volume.finish();
        self.lock.unlock();
    }

    fn get(self: *Mount, ino: u32, parent_ino: u64, name: []const u8) Error!*Node {
        if (self.nodes[ino]) |existing| return existing;
        const info = self.volume.stat(ino) catch |e| return translate(e);
        const node = try self.volume.allocator.create(Node);
        node.* = .{
            .fs = self,
            .id = ino,
            .info = info,
            .vnode = switch (info.kind) {
                .file => Vnode.init(.file, info.mode, &Node.files),
                .directory => Vnode.init(.directory, info.mode, &Node.dirs),
                .symlink => Vnode.init(.symlink, info.mode, &Node.links),
            },
        };
        if (parent_ino != 0) node.target.bind(parent_ino, name);
        node.vnode.notify_target = &node.target;
        self.nodes[ino] = node;
        return node;
    }
};

const Node = struct {
    fs: *Mount,
    vnode: Vnode,
    id: u32,
    info: ext.Stat,
    target: @import("notify_state.zig").Target = .{},
    orphan: std.ArrayList(u8) = .empty,

    const dirs = v.VnodeOps{
        .owner_access = true,
        .lookup = lookup,
        .parent = parent,
        .readdir = readdir,
        .create = create,
        .mkdir = mkdir,
        .symlink = symlink,
        .link = link,
        .rename = rename,
        .unlink = unlink,
        .chmod = chmod,
        .set_times = setTimes,
        .stat = stat,
        .sync = sync,
        .destroy = destroy,
    };
    const files = v.VnodeOps{
        .owner_access = true,
        .read = read,
        .link = link,
        .asVmo = snapshot,
        .write = write,
        .append = append,
        .parent = parent,
        .truncate = truncate,
        .stat = stat,
        .sync = sync,
        .chmod = chmod,
        .set_times = setTimes,
        .destroy = destroy,
    };
    const links = v.VnodeOps{
        .parent = parent,
        .readlink = readlink,
        .link = link,
        .stat = stat,
        .destroy = destroy,
    };

    fn from(node: *Vnode) *Node {
        return @fieldParentPtr("vnode", node);
    }

    fn retain(self: *Node) *Vnode {
        self.vnode.retain();
        return &self.vnode;
    }

    fn refreshed(self: *Node) Error!ext.Stat {
        return self.fs.volume.stat(self.id) catch |e| return translate(e);
    }

    fn commit(self: *Node) Error!void {
        const info = try self.refreshed();
        self.fs.volume.commit() catch |e| return translate(e);
        self.info = info;
    }

    fn lookup(dir: *Vnode, name: []const u8) Error!*Vnode {
        const self = from(dir);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        const entry = fs.volume.lookup(self.id, name) catch |e| return translate(e);
        return (try fs.get(entry.ino, dir.ino, entry.name)).retain();
    }

    fn readdir(dir: *Vnode, index: usize) Error!?v.DirEntry {
        const self = from(dir);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        if (index == 0) return .init(dir.ino, .directory, ".");
        if (index == 1) {
            const up = fs.volume.lookup(self.id, "..") catch |e| return translate(e);
            const item = try fs.get(up.ino, 0, "");
            return .init(item.vnode.ino, .directory, "..");
        }
        const entry = (fs.volume.entryAt(self.id, index - 2) catch |e| return translate(e)) orelse return null;
        const item = try fs.get(entry.ino, dir.ino, entry.name);
        return .init(item.vnode.ino, item.vnode.kind, entry.name);
    }

    fn parent(node: *Vnode, out: ?*v.DirEntry) Error!*Vnode {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        if (self.info.links == 0) return error.NotFound;
        // A regular file can have several names. Resolve its current
        // notification name only while holding the namespace mutex.
        for (fs.nodes) |slot| {
            const dir = slot orelse continue;
            if (dir.vnode.ino != self.target.parent) continue;
            if (out) |entry| entry.* = .init(node.ino, node.kind, self.target.name());
            return dir.retain();
        }
        const other = fs.volume.nameOf(self.id) catch |e| return translate(e);
        const dir = try fs.get(other.dir, 0, "");
        notify.rebind(&self.target, dir.vnode.ino, other.name);
        if (out) |entry| entry.* = .init(node.ino, node.kind, other.name);
        return dir.retain();
    }

    fn make(dir: *Vnode, name: []const u8, kind: ext.Kind, mode: u32, target: []const u8) Error!*Vnode {
        const self = from(dir);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        const id = fs.volume.create(self.id, name, kind, mode, target, clock()) catch |e| return translate(e);
        const node = try fs.get(id, dir.ino, name);
        errdefer {
            fs.nodes[id] = null;
            node.vnode.release();
        }
        try self.commit();
        notify.created(dir.ino, name, kind == .directory);
        return node.retain();
    }

    fn mkdir(dir: *Vnode, name: []const u8, mode: u32) Error!*Vnode {
        return make(dir, name, .directory, mode, "");
    }

    fn create(dir: *Vnode, name: []const u8, mode: u32) Error!*Vnode {
        return make(dir, name, .file, mode, "");
    }

    fn symlink(dir: *Vnode, name: []const u8, target: []const u8) Error!void {
        const node = try make(dir, name, .symlink, 0o777, target);
        node.release();
    }

    fn link(dir: *Vnode, name: []const u8, source: *Vnode) Error!void {
        if (source.ops != &files and source.ops != &links) return error.CrossDevice;
        const self = from(dir);
        const fs = self.fs;
        const src = from(source);
        if (src.fs != fs) return error.CrossDevice;
        fs.lock.lock();
        defer fs.finish();
        if (src.info.links == 0) return error.NotFound;
        fs.volume.link(self.id, name, src.id, clock()) catch |e| return translate(e);
        const info = try src.refreshed();
        try self.commit();
        src.info = info;
        notify.created(dir.ino, name, false);
        notify.activity(source, events.IN_ATTRIB);
    }

    // Reserve the orphan copy before publishing the last unlink. A later
    // close can then release memory without performing block I/O.
    const Removal = struct {
        node: *Node,
        saved: std.ArrayList(u8) = .empty,
        alias: ?v.DirEntry = null,

        fn prepare(node: *Node) Error!Removal {
            var result: Removal = .{ .node = node };
            if (node.vnode.ref_count.load(.acquire) == 1) return result;
            if (node.vnode.kind == .directory) return error.Busy;
            if (node.info.links == 1) {
                try result.saved.resize(node.fs.volume.allocator, node.info.size);
                errdefer result.deinit(node.fs.volume.allocator);
                const n = node.fs.volume.read(node.id, 0, result.saved.items) catch |e| return translate(e);
                if (n != node.info.size) return error.IoError;
            }
            return result;
        }

        fn deinit(self: *Removal, allocator: std.mem.Allocator) void {
            self.saved.deinit(allocator);
        }

        fn findAlias(self: *Removal) Error!void {
            const node = self.node;
            if (node.info.links == 1 or node.vnode.kind == .directory) return;
            const other = node.fs.volume.nameOf(node.id) catch |e| return translate(e);
            const dir = try node.fs.get(other.dir, 0, "");
            self.alias = .init(dir.vnode.ino, .directory, other.name);
        }

        fn publish(self: *Removal, now: u32) notify.Victim {
            const node = self.node;
            if (self.alias) |alias| {
                notify.rebind(&node.target, alias.ino, alias.name());
                node.info.links -= 1;
            } else {
                node.fs.nodes[node.id] = null;
                node.orphan = self.saved;
                self.saved = .empty;
                node.info.links = 0;
            }
            node.info.change = now;
            return .{ .ino = node.vnode.ino, .is_dir = node.vnode.kind == .directory, .retained = &node.target, .linked = self.alias != null };
        }
    };

    fn unlink(dir: *Vnode, name: []const u8, is_dir: bool) Error!void {
        const self = from(dir);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        const entry = fs.volume.lookup(self.id, name) catch |e| return translate(e);
        const node = try fs.get(entry.ino, dir.ino, name);
        var removal = try Removal.prepare(node);
        defer removal.deinit(fs.volume.allocator);
        const now = clock();
        fs.volume.unlink(self.id, name, is_dir, now) catch |e| return translate(e);
        try removal.findAlias();
        try self.commit();
        notify.removed(dir.ino, name, removal.publish(now));
        if (node.info.links == 0) node.vnode.release();
    }

    fn rename(src: *Vnode, old: []const u8, dest: *Vnode, name: []const u8, exclusive: bool) Error!void {
        const a = from(src);
        const b = from(dest);
        const fs = a.fs;
        if (fs != b.fs) return error.CrossDevice;
        fs.lock.lock();
        defer fs.finish();
        const entry = fs.volume.lookup(a.id, old) catch |e| return translate(e);
        const node = try fs.get(entry.ino, src.ino, old);
        var victim: ?Removal = null;
        if (fs.volume.lookup(b.id, name)) |prev| {
            if (exclusive) return error.AlreadyExists;
            if (prev.ino == entry.ino) return;
            victim = try Removal.prepare(try fs.get(prev.ino, dest.ino, name));
        } else |e| if (e != error.NotFound) return translate(e);
        defer if (victim) |*removal| removal.deinit(fs.volume.allocator);
        const now = clock();
        fs.volume.rename(a.id, old, b.id, name, exclusive, now) catch |e| return translate(e);
        if (victim) |*removal| try removal.findAlias();
        const next = try b.refreshed();
        try a.commit();
        b.info = next;
        node.info.change = now;
        notify.moved(&node.target, node.vnode.ino, entry.kind == .directory, src.ino, old, dest.ino, name, if (victim) |*removal| removal.publish(now) else null);
        _ = v.move_generation.fetchAdd(1, .release);
        if (victim) |removal| {
            if (removal.node.info.links == 0) removal.node.vnode.release();
        }
    }

    fn read(node: *Vnode, offset: u64, dst: []u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        return self.readLocked(offset, dst);
    }

    fn readLocked(self: *Node, offset: u64, dst: []u8) Error!usize {
        if (self.info.links == 0) {
            const data = self.orphan.items;
            if (offset >= data.len) return 0;
            const n = @min(dst.len, data.len - offset);
            @memcpy(dst[0..n], data[offset..][0..n]);
            return n;
        }
        return self.fs.volume.read(self.id, offset, dst) catch |e| return translate(e);
    }

    fn snapshot(node: *Vnode, allocator: std.mem.Allocator) Error!*mm.VmObject {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const size = self.info.size;
        if (size == 0) return error.InvalidPath;
        const copy = mm.VmObject.createAnonymous(allocator, size) catch return error.OutOfMemory;
        errdefer copy.release();
        var offset: usize = 0;
        while (offset < size) : (offset += mm.page_size) {
            const page = copy.pagePhys(offset / mm.page_size).?;
            const dst = page.toManyPtr(u8)[0..@min(mm.page_size, size - offset)];
            if (try self.readLocked(offset, dst) != dst.len) return error.IoError;
        }
        return copy;
    }

    fn readlink(node: *Vnode, dst: []u8) Error![]const u8 {
        const n = try read(node, 0, dst);
        return dst[0..n];
    }

    fn write(node: *Vnode, offset: u64, bytes: []const u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        return self.writeLocked(offset, bytes);
    }

    fn append(node: *Vnode, bytes: []const u8, ceiling: u64) Error!v.Appended {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const offset = self.info.size;
        const n = try v.writePrefix(offset, bytes.len, ceiling);
        const wrote = try self.writeLocked(offset, bytes[0..n]);
        return .{ .end = offset + wrote, .count = wrote };
    }

    fn resizeOrphan(self: *Node, size: u64, now: u32) Error!void {
        if (size > ext.max_size) return error.FileTooLarge;
        const old = self.orphan.items.len;
        try self.orphan.resize(self.fs.volume.allocator, size);
        if (old < size) @memset(self.orphan.items[old..], 0);
        self.info.size = @intCast(size);
        self.info.modify = now;
        self.info.change = now;
    }

    fn writeLocked(self: *Node, offset: u64, bytes: []const u8) Error!usize {
        if (bytes.len == 0) return 0;
        const now = clock();
        if (self.info.links == 0) {
            try self.resizeOrphan(@max(self.info.size, offset +| bytes.len), now);
            @memcpy(self.orphan.items[offset..][0..bytes.len], bytes);
        } else {
            self.fs.volume.write(self.id, offset, bytes, now) catch |e| return translate(e);
            try self.commit();
        }
        return bytes.len;
    }

    fn truncate(node: *Vnode, size: u64, ceiling: u64) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        try v.checkResize(self.info.size, size, ceiling);
        const now = clock();
        if (self.info.links == 0) return self.resizeOrphan(size, now);
        self.fs.volume.truncate(self.id, size, now) catch |e| return translate(e);
        try self.commit();
    }

    fn chmod(node: *Vnode, mode: u32) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const now = clock();
        if (self.info.links == 0) {
            self.info.mode = @truncate(mode & 0o7777);
            self.info.change = now;
        } else {
            self.fs.volume.chmod(self.id, mode, now) catch |e| return translate(e);
            try self.commit();
        }
        notify.activity(node, events.IN_ATTRIB);
    }

    fn stamps(self: *Node) times.Times {
        return .{
            .access = .{ .sec = self.info.access },
            .modify = .{ .sec = self.info.modify },
            .change = .{ .sec = self.info.change },
        };
    }

    fn setTimes(node: *Vnode, update: times.Update) Error!void {
        if (update.omitted()) return;
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const now = v.now();
        var next = self.stamps();
        next.apply(update, now);
        if (self.info.links == 0) {
            self.info.access = seconds(next.access);
            self.info.modify = seconds(next.modify);
            self.info.change = seconds(now);
        } else {
            self.fs.volume.setTimes(self.id, seconds(next.access), seconds(next.modify), seconds(now)) catch |e| return translate(e);
            try self.commit();
        }
        notify.activity(node, events.IN_ATTRIB);
    }

    fn stat(node: *Vnode) v.NodeStat {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return .{
            .ino = node.ino,
            .kind = node.kind,
            .mode = self.info.mode,
            .size = self.info.size,
            .sectors_used = if (self.info.links != 0) self.info.sectors_used else null,
            .links = self.info.links,
            .times = self.stamps(),
        };
    }

    fn sync(node: *Vnode, _: u64, _: u64) Error!void {
        const fs = from(node).fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (fs.volume.failed) return error.IoError;
        try fs.volume.disk.flush();
    }

    fn destroy(node: *Vnode) void {
        const self = from(node);
        const fs = self.fs;
        const allocator = fs.volume.allocator;
        notify.retired(node);
        self.orphan.deinit(allocator);
        // Mounts are immutable after boot. Only a failed mount can drop
        // the root before it transfers ownership to the namespace.
        if (self.id == ext.root) {
            allocator.free(fs.nodes);
            fs.volume.deinit();
            allocator.destroy(fs);
        }
        allocator.destroy(self);
    }
};

/// Acquire the data volume only after validating all block groups.
pub fn mount(allocator: std.mem.Allocator, disk: block.Device, family: *ext.Family) Error!*Vnode {
    const volume = ext.Volume.mount(allocator, disk) catch |e| return translate(e);
    errdefer volume.deinit();
    family.* = volume.family;
    if (volume.log.pending != 0)
        @import("../../ke/log.zig").info(.vfs, "ext recovery completed ({d} blocks)", .{volume.log.pending});
    defer volume.finish();
    const fs = try allocator.create(Mount);
    errdefer allocator.destroy(fs);
    const nodes = try allocator.alloc(?*Node, volume.count + 1);
    errdefer allocator.free(nodes);
    @memset(nodes, null);
    fs.* = .{ .volume = volume, .nodes = nodes };
    return &(try fs.get(ext.root, 0, "")).vnode;
}
