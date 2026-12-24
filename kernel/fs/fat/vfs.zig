//! Layer 3 VFS adapter for the FAT data disk. One sleepable mutex protects
//! the volume and its queue. File vnodes retain the root. Their destructors
//! only drop references and never issue I/O or acquire a sleepable lock.

const std = @import("std");
const notify = @import("../events/notify.zig");
const event = @import("cater_abi").inotify;
const fat = @import("volume.zig");
const block = @import("../../drivers/block/device.zig");
const Mutex = @import("../../core/sync/mutex.zig").Mutex;
const vnode = @import("../vfs/vnode.zig");
const Vnode = vnode.Vnode;
const Error = vnode.VfsError;
const mm = @import("../../memory/vmo.zig");
const frame = @import("../../memory/frame.zig");
const vm = @import("../../memory/address_space.zig");

// Counts occupied file-cache slots, independently of mapping aliases.
// Final cache destruction can overlap a fault on a different cache.
var resident_slots: std.atomic.Value(usize) = .init(0);

/// Physical memory currently held by file-backed FAT mappings.
pub fn cachedBytes() usize {
    return resident_slots.load(.monotonic) * mm.page_size;
}

const Slot = struct {
    offset: u64,
    phys: vm.PhysAddr,

    fn install(where: *?Slot, page: Slot) void {
        std.debug.assert(where.* == null);
        where.* = page;
        _ = resident_slots.fetchAdd(1, .monotonic);
    }

    fn detach(where: *?Slot) void {
        std.debug.assert(where.* != null);
        where.* = null;
        _ = resident_slots.fetchSub(1, .monotonic);
    }

    fn bytes(self: Slot) []u8 {
        return self.phys.toManyPtr(u8)[0..mm.page_size];
    }
};

const Cache = struct {
    link: std.DoublyLinkedList.Node = .{},
    record: *fat.Record,
    pages: vnode.FilePages,
    // Bound memory per *file*, independently of file size, offsets and the
    // number of aliases. Each occupied slot owns one physical reference.
    slots: [64]?Slot = @splat(null),
    hand: usize = 0,

    fn find(self: *Cache, offset: u64) ?Slot {
        const base = std.mem.alignBackward(u64, offset, mm.page_size);
        for (&self.slots) |slot| {
            if (slot) |page| if (page.offset == base) return page;
        }
        return null;
    }

    fn flushPage(self: *Cache, page: Slot, start: u64, end: u64) Error!void {
        const left = @max(page.offset, start);
        const right = @min(page.offset + mm.page_size, self.record.size(), end);
        if (left >= right) return;
        const fs = Node.from(self.pages.owner).fs;
        const n = right - left;
        const bytes = fs.scratch[0..n];
        @memcpy(bytes, page.bytes()[left - page.offset ..][0..n]);
        if (try fs.volume.read(self.record, left, fs.saved[0..n]) != n) return error.IoError;
        if (!std.mem.eql(u8, bytes, fs.saved[0..n])) _ = try fs.volume.write(self.record, left, bytes);
    }

    // Invalidate all translations before comparing the page with disk.
    // A transient HHDM usercopy pin may still hold a reference. In that
    // case the slot stays live and the clock hand tries another candidate.
    fn recycle(self: *Cache) Error!?vm.PhysAddr {
        for (0..self.slots.len) |_| {
            const index = self.hand;
            self.hand = (index + 1) % self.slots.len;
            const page = self.slots[index] orelse continue;
            self.pages.pager.revoke(page.offset);
            if (frame.refCount(page.phys) != 1) continue;
            try self.flushPage(page, page.offset, page.offset + mm.page_size);
            Slot.detach(&self.slots[index]);
            @memset(page.bytes(), 0);
            return page.phys;
        }
        return null;
    }

    /// The MM calls this with the provider mutex held and no VM spinlock.
    fn load(pager: *vm.Pager, offset: u64) ?vm.LoadedPage {
        const pages: *vnode.FilePages = @fieldParentPtr("pager", pager);
        const self: *Cache = @fieldParentPtr("pages", pages);
        const fs = Node.from(pages.owner).fs;
        if (fs.volume.failed or offset >= self.record.size()) return null;
        if (self.find(offset)) |page| return .{ .phys = page.phys };
        var phys: ?vm.PhysAddr = null;
        for (&self.slots) |slot| {
            if (slot == null) {
                phys = frame.allocZeroedPage();
                break;
            }
        }
        const pa = phys orelse (self.recycle() catch return null) orelse return null;
        const page = Slot{ .phys = pa, .offset = offset };
        _ = fs.volume.read(self.record, offset, page.bytes()) catch {
            _ = frame.decRef(pa);
            return null;
        };
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                Slot.install(slot, page);
                return .{ .phys = pa, .from_storage = true };
            }
        }
        unreachable;
    }

    // Faults cannot reinsert pages until the volume lock is released.
    // Refuse a racing usercopy before modifying either the FAT or cache.
    fn prepareResize(self: *Cache, boundary: u64) Error!void {
        for (&self.slots) |slot| {
            const page = slot orelse continue;
            if (page.offset + mm.page_size <= boundary) continue;
            self.pages.pager.revoke(page.offset);
            if (frame.refCount(page.phys) != 1) return error.Busy;
        }
    }

    fn resized(self: *Cache, old: u64) void {
        const size = self.record.size();
        const boundary = @min(old, size);
        for (&self.slots) |*slot| {
            const page = slot.* orelse continue;
            if (page.offset >= size) {
                _ = frame.decRef(page.phys);
                Slot.detach(slot);
            } else if (page.offset + mm.page_size > boundary) {
                // Stores into the last page's padding must never become
                // file contents when a later operation advances EOF.
                @memset(page.bytes()[boundary - page.offset ..], 0);
            }
        }
    }

    fn overlay(self: *Cache, offset: u64, src: []const u8) void {
        for (&self.slots) |slot| {
            const page = slot orelse continue;
            const start = @max(offset, page.offset);
            const end = @min(offset + src.len, page.offset + mm.page_size);
            if (start < end) @memcpy(page.bytes()[start - page.offset ..][0 .. end - start], src[start - offset .. end - offset]);
        }
    }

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
        pages.pager.deinit();
        for (&cache.slots) |*slot| {
            const page = slot.* orelse continue;
            Slot.detach(slot);
            _ = frame.decRef(page.phys);
        }
        fs.volume.allocator.destroy(cache);
        owner.release();
    }
};

const Mount = struct {
    root_target: @import("../events/notify_state.zig").Target = .{},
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
        .set_times = setTimes,
        .stat = stat,
        .destroy = destroy,
    };

    const file_ops = vnode.VnodeOps{
        .parent = parent,
        .read = read,
        .write = write,
        .append = append,
        .asVmo = snapshot,
        .share = share,
        .truncate = truncate,
        .sync = sync,
        .set_times = setTimes,
        .stat = stat,
        .destroy = destroy,
    };

    // A DOS read-only file must also reject writable opens and shared
    // mappings before a user can dirty a cached page.
    const readonly_ops = blk: {
        var ops = file_ops;
        ops.owner_access = true;
        break :blk ops;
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
        const node = fsNode(fs, child, record);
        if (op != .lookup) notify.created(self.vnode.ino, record.name, record.subdir != null);
        return node;
    }

    fn parent(node: *Vnode, entry: ?*vnode.DirEntry) Error!*Vnode {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (fs.volume.failed) return error.IoError;
        const record = self.record orelse return error.NotFound;
        if (entry) |out| out.* = vnode.DirEntry.init(node.ino, node.kind, record.name);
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
                Vnode.init(.file, if (record.readonly) 0o444 else 0o644, if (record.readonly) &readonly_ops else &file_ops),
        };
        child.vnode.ino = record.ino;
        child.vnode.notify_target = &record.target;
        const parent_ino = if (record.parent.owner) |owner| owner.ino else fs.root.vnode.ino;
        // The volume mutex serializes initialization before the first
        // vnode escapes. Later moves take both volume and notification locks.
        if (record.target.parent == 0) record.target.bind(parent_ino, record.name);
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
        if (index == 0) try self.fs.volume.accessed(self.record);
        const record = records[index];
        return vnode.DirEntry.init(record.ino, if (record.subdir != null) .directory else .file, record.name);
    }

    fn unlink(node: *Vnode, name: []const u8, is_dir: bool) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const record = try self.fs.volume.lookup(self.directory(), name);
        const old = vnode.DirEntry.init(record.ino, if (is_dir) .directory else .file, record.name);
        try self.fs.volume.unlink(self.directory(), name, is_dir);
        notify.removed(node.ino, old.name(), .{ .ino = old.ino, .is_dir = is_dir });
    }

    fn rename(src: *Vnode, old: []const u8, dest: *Vnode, name: []const u8, exclusive: bool) Error!void {
        const a = from(src);
        const b = from(dest);
        if (a.fs != b.fs) return error.CrossDevice;
        a.fs.lock.lock();
        defer a.fs.lock.unlock();
        // The volume frees the replaced record and the source's old name
        // before returning. Save numeric identities and the canonical name.
        const source = try a.fs.volume.lookup(a.directory(), old);
        const previous = vnode.DirEntry.init(source.ino, if (source.subdir != null) .directory else .file, source.name);
        const target = a.fs.volume.lookup(b.directory(), name) catch |err| switch (err) {
            error.NotFound => null,
            else => return err,
        };
        const victim: ?notify.Victim = if (target != null and target.? != source)
            .{ .ino = target.?.ino, .is_dir = target.?.subdir != null }
        else
            null;
        try a.fs.volume.rename(a.directory(), old, b.directory(), name, exclusive);
        if (src.ino == dest.ino and std.mem.eql(u8, previous.name(), source.name)) return;
        notify.moved(&source.target, source.ino, source.subdir != null, src.ino, previous.name(), dest.ino, source.name, victim);
        _ = vnode.move_generation.fetchAdd(1, .release);
    }

    fn sync(node: *Vnode, offset: u64, length: u64) Error!void {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (self.record) |record| {
            if (fs.find(record)) |cache| {
                for (&cache.slots) |slot| {
                    if (slot) |page| try cache.flushPage(page, offset, offset +| length);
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
            var done: usize = 0;
            while (done < n) {
                const pos = offset + done;
                const skip = pos % mm.page_size;
                const chunk = @min(n - done, mm.page_size - skip);
                const dest = dst[done..][0..chunk];
                if (cache.find(pos)) |page| {
                    @memcpy(dest, page.bytes()[skip..][0..chunk]);
                } else if (try self.fs.volume.read(record, pos, dest) != chunk) return error.IoError;
                done += chunk;
            }
            return n;
        }
        return self.fs.volume.read(record, offset, dst);
    }

    fn read(node: *Vnode, offset: u64, dst: []u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const n = try self.readLocked(offset, dst);
        if (n != 0) try self.fs.volume.accessed(self.record);
        return n;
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
        const copy = try self.copyLocked(allocator);
        errdefer copy.release();
        try self.fs.volume.accessed(self.record);
        return copy;
    }

    fn share(node: *Vnode) Error!*vnode.FilePages {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (fs.volume.failed) return error.IoError;
        try fs.volume.accessed(self.record);
        if (fs.find(self.record.?)) |cache| {
            cache.pages.retain();
            return &cache.pages;
        }
        const allocator = fs.volume.allocator;
        const cache = try allocator.create(Cache);
        cache.* = .{
            .record = self.record.?,
            .pages = .{
                .owner = node,
                .pager = .{ .mutex = &fs.lock, .allocator = allocator, .load = Cache.load },
                .release = Cache.release,
            },
        };
        node.retain();
        fs.mappings.append(&cache.link);
        return &cache.pages;
    }

    fn writeLocked(self: *Node, offset: u64, src: []const u8) Error!usize {
        const record = self.record.?;
        const old = record.size();
        const mapped = self.fs.find(record);
        if (mapped) |cache| {
            if (src.len > old -| offset) try cache.prepareResize(old);
        }
        const n = try self.fs.volume.write(record, offset, src);
        if (mapped) |cache| {
            if (old != record.size()) cache.resized(old);
            if (n != 0) cache.overlay(offset, src[0..n]);
        }
        return n;
    }

    fn write(node: *Vnode, offset: u64, src: []const u8) Error!usize {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        return self.writeLocked(offset, src);
    }

    fn append(node: *Vnode, src: []const u8, ceiling: u64) Error!vnode.Appended {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const offset = self.record.?.size();
        const allowed = try vnode.writePrefix(offset, src.len, ceiling);
        const n = try self.writeLocked(offset, src[0..allowed]);
        return .{ .end = offset + n, .count = n };
    }

    fn truncate(node: *Vnode, new_size: u64, ceiling: u64) Error!void {
        const self = from(node);
        self.fs.lock.lock();
        defer self.fs.lock.unlock();
        const record = self.record.?;
        const old = record.size();
        try vnode.checkResize(old, new_size, ceiling);
        const mapped = self.fs.find(record);
        if (new_size != old) {
            if (mapped) |cache| try cache.prepareResize(@min(old, new_size));
        }
        try self.fs.volume.resize(record, new_size);
        if (new_size != old) {
            if (mapped) |cache| cache.resized(old);
        }
        notify.activity(node, event.IN_MODIFY);
    }

    fn setTimes(node: *Vnode, update: @import("../vfs/timestamps.zig").Update) Error!void {
        const self = from(node);
        const fs = self.fs;
        fs.lock.lock();
        defer fs.lock.unlock();
        if (update.omitted()) return;
        // Write older mapped changes before applying an explicit timestamp.
        // A later sync of these same bytes must not replace the caller's date.
        if (self.record) |record| {
            if (fs.find(record)) |cache| {
                for (cache.slots) |slot| if (slot) |page|
                    try cache.flushPage(page, 0, std.math.maxInt(u64));
            }
        }
        try fs.volume.setTimes(self.record, update);
        notify.activity(node, event.IN_ATTRIB);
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
            .times = if (self.record) |record| record.times else self.fs.volume.root_times,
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
pub fn mount(allocator: std.mem.Allocator, disk: block.Device, family: *[]const u8) Error!*Vnode {
    const fs = try allocator.create(Mount);
    errdefer allocator.destroy(fs);
    fs.* = .{
        .root = .{ .vnode = Vnode.init(.directory, 0o755, &Node.dir_ops), .fs = fs, .record = null },
        .volume = try fat.Volume.mount(allocator, disk),
    };
    family.* = fs.volume.fs.family.label();
    fs.root.vnode.notify_target = &fs.root_target;
    fs.volume.useClock(vnode.now);
    if (fs.volume.recovery != .clean) {
        @import("../../core/diagnostics/log.zig").info(.vfs, "{s} recovery completed ({s})", .{ family.*, @tagName(fs.volume.recovery) });
    }
    return &fs.root.vnode;
}
