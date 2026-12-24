//! Layer 3 VFS adapter for lwext4. One sleepable mutex serializes all
//! disk and RAM operations and protects cached metadata. Linked inodes
//! own a cache reference. Detached files live in RAM until final close.
//! A vnode destructor never waits for a disk operation.

const std = @import("std");
const block = @import("../../drivers/block/device.zig");
const Mutex = @import("../../core/sync/mutex.zig").Mutex;
const ext = @import("lwext4.zig");
const v = @import("../vfs/vnode.zig");
const mm = @import("../../memory/vmo.zig");
const notify = @import("../events/notify.zig");
const events = @import("cater_abi").inotify;
const times = @import("../vfs/timestamps.zig");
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
            .precise = if (self.volume.memory != null) times.Times.create(v.now()) else null,
            .vnode = switch (info.kind) {
                .file => Vnode.init(.file, info.mode, &Node.files),
                .directory => Vnode.init(.directory, info.mode, &Node.dirs),
                .symlink => Vnode.init(.symlink, info.mode, &Node.links),
                .socket => Vnode.init(.socket, info.mode, &Node.sockets),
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
    // Volatile inodes stay cached until final unlink. Their subsecond
    // timestamps never need encoding in the ext2 on-disk fields.
    precise: ?times.Times,
    target: @import("../events/notify_state.zig").Target = .{},
    orphan: ext.Detached = .{},

    const dirs = v.VnodeOps{
        .owner_access = true,
        .lookup = lookup,
        .parent = parent,
        .readdir = readdir,
        .create = create,
        .create_socket = createSocket,
        .unlink_socket = unlinkSocket,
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
        .set_times = setTimes,
        .link = link,
        .stat = stat,
        .destroy = destroy,
    };

    const sockets = v.VnodeOps{
        .owner_access = true,
        .parent = parent,
        .chmod = chmod,
        .set_times = setTimes,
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

    fn accessed(self: *Node) void {
        if (self.precise) |*stamp| stamp.read(v.now());
    }

    fn modified(self: *Node, now: times.Stamp) void {
        if (self.precise) |*stamp| stamp.write(now);
    }

    fn changed(self: *Node, now: times.Stamp) void {
        self.info.change = seconds(now);
        if (self.precise) |*stamp| stamp.change = now;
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
        if (index == 0) {
            self.accessed();
            return .init(dir.ino, .directory, ".");
        }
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
        const now = v.now();
        const id = fs.volume.create(self.id, name, kind, mode, target, seconds(now)) catch |e| return translate(e);
        const node = try fs.get(id, dir.ino, name);
        errdefer {
            fs.nodes[id] = null;
            node.vnode.release();
        }
        try self.commit();
        self.modified(now);
        if (node.precise != null) node.precise = times.Times.create(now);
        notify.created(dir.ino, name, kind == .directory);
        return node.retain();
    }

    fn mkdir(dir: *Vnode, name: []const u8, mode: u32) Error!*Vnode {
        return make(dir, name, .directory, mode, "");
    }

    fn create(dir: *Vnode, name: []const u8, mode: u32) Error!*Vnode {
        return make(dir, name, .file, mode, "");
    }

    fn createSocket(dir: *Vnode, name: []const u8, mode: u32) Error!*Vnode {
        return make(dir, name, .socket, mode, "");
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
        const now = v.now();
        fs.volume.link(self.id, name, src.id, seconds(now)) catch |e| return translate(e);
        const info = try src.refreshed();
        try self.commit();
        self.modified(now);
        src.info = info;
        src.changed(now);
        notify.created(dir.ino, name, false);
        notify.activity(source, events.IN_ATTRIB);
    }

    // Reserve the orphan copy before publishing the last unlink. A later
    // close can then release memory without performing block I/O.
    const Removal = struct {
        node: *Node,
        saved: ext.Detached = .{},
        alias: ?v.DirEntry = null,

        fn prepare(node: *Node) Error!Removal {
            var result: Removal = .{ .node = node };
            if (node.vnode.ref_count.load(.acquire) == 1) return result;
            if (node.vnode.kind == .directory) return error.Busy;
            if (node.info.links == 1) {
                result.saved = node.fs.volume.preserve(node.id) catch |e| return translate(e);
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

        fn publish(self: *Removal, now: times.Stamp) notify.Victim {
            const node = self.node;
            if (self.alias) |alias| {
                notify.rebind(&node.target, alias.ino, alias.name());
                node.info.links -= 1;
            } else {
                node.fs.nodes[node.id] = null;
                node.orphan = self.saved;
                self.saved = .{};
                node.info.links = 0;
            }
            node.changed(now);
            return .{ .ino = node.vnode.ino, .is_dir = node.vnode.kind == .directory, .retained = &node.target, .linked = self.alias != null };
        }
    };

    fn unlink(dir: *Vnode, name: []const u8, is_dir: bool) Error!void {
        return remove(dir, name, is_dir, null);
    }

    fn unlinkSocket(dir: *Vnode, name: []const u8, ino: u64) Error!void {
        return remove(dir, name, false, ino);
    }

    fn remove(dir: *Vnode, name: []const u8, is_dir: bool, socket: ?u64) Error!void {
        const self = from(dir);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.finish();
        const entry = fs.volume.lookup(self.id, name) catch |e| return translate(e);
        const node = try fs.get(entry.ino, dir.ino, name);
        // An ext inode number may be recycled. Compare the VFS identity
        // under the same lock that publishes the directory edit.
        if (socket) |ino| {
            if (node.vnode.kind != .socket or node.vnode.ino != ino) return error.NotFound;
        }
        if (is_dir and entry.kind != .directory) return error.NotADirectory;
        if (!is_dir and entry.kind == .directory) return error.IsADirectory;
        var removal = try Removal.prepare(node);
        defer removal.deinit(fs.volume.allocator);
        const now = v.now();
        fs.volume.unlink(self.id, name, is_dir, seconds(now)) catch |e| return translate(e);
        try removal.findAlias();
        try self.commit();
        self.modified(now);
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
        const now = v.now();
        fs.volume.rename(a.id, old, b.id, name, exclusive, seconds(now)) catch |e| return translate(e);
        if (victim) |*removal| try removal.findAlias();
        const next = try b.refreshed();
        try a.commit();
        b.info = next;
        a.modified(now);
        if (a != b) b.modified(now);
        node.changed(now);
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
        const n = try self.readLocked(offset, dst);
        if (n != 0) self.accessed();
        return n;
    }

    fn readLocked(self: *Node, offset: u64, dst: []u8) Error!usize {
        if (self.info.links == 0) {
            if (offset >= self.info.size) return 0;
            const n = @min(dst.len, self.info.size - offset);
            self.orphan.read(offset, dst[0..n]);
            return n;
        }
        return self.fs.volume.read(self.id, offset, dst) catch |e| return translate(e);
    }

    fn snapshot(node: *Vnode, allocator: std.mem.Allocator) Error!*mm.VmObject {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const size = self.info.size;
        const copy = mm.VmObject.createAnonymous(allocator, @max(size, mm.page_size)) catch return error.OutOfMemory;
        errdefer copy.release();
        var offset: usize = 0;
        while (offset < size) : (offset += mm.page_size) {
            const page = copy.pagePhys(offset / mm.page_size).?;
            const dst = page.toManyPtr(u8)[0..@min(mm.page_size, size - offset)];
            if (try self.readLocked(offset, dst) != dst.len) return error.IoError;
        }
        if (size != 0) self.accessed();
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

    fn resizeOrphan(self: *Node, size: u64, now: times.Stamp) void {
        self.orphan.shrink(self.fs.volume.allocator, self.info.size, size);
        self.info.size = @intCast(size);
        self.info.modify = seconds(now);
        self.info.change = seconds(now);
    }

    fn writeLocked(self: *Node, offset: u64, bytes: []const u8) Error!usize {
        if (bytes.len == 0) return 0;
        const now = v.now();
        if (self.info.links == 0) {
            if (offset > ext.max_size or bytes.len > ext.max_size - offset) return error.FileTooLarge;
            try self.orphan.write(self.fs.volume.allocator, offset, bytes);
            self.resizeOrphan(@max(self.info.size, offset + bytes.len), now);
        } else {
            self.fs.volume.write(self.id, offset, bytes, seconds(now)) catch |e| return translate(e);
            try self.commit();
        }
        self.modified(now);
        return bytes.len;
    }

    fn truncate(node: *Vnode, size: u64, ceiling: u64) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        try v.checkResize(self.info.size, size, ceiling);
        const now = v.now();
        if (self.info.links == 0) {
            if (size > ext.max_size) return error.FileTooLarge;
            self.resizeOrphan(size, now);
        } else {
            self.fs.volume.truncate(self.id, size, seconds(now)) catch |e| return translate(e);
            try self.commit();
        }
        self.modified(now);
        notify.activity(node, events.IN_MODIFY);
    }

    fn chmod(node: *Vnode, mode: u32) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.finish();
        const now = v.now();
        if (self.info.links == 0) {
            self.info.mode = @truncate(mode & 0o7777);
        } else {
            self.fs.volume.chmod(self.id, mode, seconds(now)) catch |e| return translate(e);
            try self.commit();
        }
        self.changed(now);
        notify.activity(node, events.IN_ATTRIB);
    }

    fn stamps(self: *Node) times.Times {
        return self.precise orelse .{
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
        if (self.precise != null) self.precise = next;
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
            .sectors_used = if (self.info.links != 0) self.info.sectors_used else self.orphan.sectorsUsed(),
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
    family.* = volume.family;
    if (volume.log.pending != 0)
        @import("../../core/diagnostics/log.zig").info(.vfs, "ext recovery completed ({d} blocks)", .{volume.log.pending});
    return mountVolume(allocator, volume);
}

/// Build and publish an empty ext2 namespace with no external backing disk.
pub fn temporary(allocator: std.mem.Allocator) Error!*Vnode {
    const volume = ext.Volume.temporary(allocator) catch |e| return translate(e);
    return mountVolume(allocator, volume);
}

fn mountVolume(allocator: std.mem.Allocator, volume: *ext.Volume) Error!*Vnode {
    errdefer volume.deinit();
    defer volume.finish();
    const fs = try allocator.create(Mount);
    errdefer allocator.destroy(fs);
    const nodes = try allocator.alloc(?*Node, volume.count + 1);
    errdefer allocator.free(nodes);
    @memset(nodes, null);
    fs.* = .{ .volume = volume, .nodes = nodes };
    return &(try fs.get(ext.root, 0, "")).vnode;
}
