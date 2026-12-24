//! Layer 3 device filesystem. The BSP initializes node identities once.
//! Devices synchronize their own data and readiness notifications.
//!
//! Exposes core pseudo-devices and hardware console endpoints:
//!   - `/dev/log` accepts a local socket binding while other names stay fixed
//!   - `/dev/kmsg` exposes independent structured log readers
//!   - `/dev/ptmx` allocates a pair with a numbered slave in `/dev/pts`
//!   - `/dev/tty` refers to the calling process's controlling terminal
//!   - `/dev/console`: Interrupt-driven NS16550A RX + dual serial/Flanterm TX
//!   - `/dev/null`:    Bit-bucket sink (writes succeed, reads return immediate EOF)
//!   - `/dev/zero`:    Infinite zero byte source
//!   - `/dev/random` and `/dev/urandom` share the optional entropy device.

const std = @import("std");
const mem = std.mem;
const Waiter = @import("../core/sched/io_wait.zig").Waiter;
const vnode_mod = @import("vfs/vnode.zig");
const entropy = @import("../drivers/entropy/service.zig");

const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const DirEntry = vnode_mod.DirEntry;
const NodeStat = vnode_mod.NodeStat;

/// Terminal services supplied by the platform at mount time. All callbacks
/// borrow their arguments and return retained vnodes on successful opens.
pub const Terminals = struct {
    open_alias: *const fn (*Vnode, u32) VfsError!*Vnode,
    open_master: *const fn (*Vnode, *Vnode) VfsError!*Vnode,
    lookup: *const fn ([]const u8) VfsError!*Vnode,
    readdir: *const fn (usize) ?DirEntry,
    poll: *const fn (?*Waiter) u16,
    read: *const fn ([]u8, bool) VfsError!usize,
    write: *const fn ([]const u8) VfsError!usize,
};

const DevKind = enum {
    root_dir,
    pts,
    ptmx,
    console,
    null_dev,
    zero_dev,
    random,
    rtc,
    kmsg,
};

const DevNode = struct {
    vnode: Vnode,
    dev_kind: DevKind,

    fn fromVnode(v: *Vnode) *DevNode {
        return @fieldParentPtr("vnode", v);
    }
};

const dev_vnode_ops = VnodeOps{
    .parent = devParent,
    .read_stream = devRead,
    .poll = devPoll,
    .write = devWrite,
    .lookup = devLookup,
    .create_socket = createSocket,
    .unlink_socket = unlinkSocket,
    .unlink = unlink,
    .readdir = devReaddir,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

const tty_ops = blk: {
    var ops = dev_vnode_ops;
    ops.open_instance = openAlias;
    break :blk ops;
};

const ptmx_ops = VnodeOps{
    .open_instance = openMaster,
    .parent = devParent,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

fn openAlias(path: *Vnode, flags: u32) VfsError!*Vnode {
    return terminals.?.open_alias(path, flags);
}

fn openMaster(path: *Vnode, _: u32) VfsError!*Vnode {
    return terminals.?.open_master(path, &pts_node.vnode);
}

const kmsg_ops = VnodeOps{
    .open_instance = @import("vfs/log_stream.zig").Stream.device,
    .parent = devParent,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

const rtc_ops = VnodeOps{
    .parent = devParent,
    .poll = devPoll,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

const random_ops = VnodeOps{
    .parent = devParent,
    .read_stream = devRead,
    .poll = devPoll,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

var root_node: DevNode = undefined;
var console_node: DevNode = undefined;
var tty_node: DevNode = undefined;
var ptmx_node: DevNode = undefined;
var pts_node: DevNode = undefined;
var null_node: DevNode = undefined;
var zero_node: DevNode = undefined;
var random_node: DevNode = undefined;
var urandom_node: DevNode = undefined;
var kmsg_node: DevNode = undefined;
var rtc_node: DevNode = undefined;
var rtc0_node: DevNode = undefined;
// The BSP binds the table once before VFS publication. Later opens
// share the original terminal identities for the life of the mount.
var terminals: ?*const Terminals = null;

/// Initializes and returns the singleton `/dev` root directory `Vnode`.
pub fn rootVnode(comptime bindings: *const Terminals) *Vnode {
    if (terminals == null) {
        root_node = .{
            .vnode = Vnode.init(.directory, 0o755, &dev_vnode_ops),
            .dev_kind = .root_dir,
        };
        console_node = .{
            .vnode = Vnode.init(.char_dev, 0o666, &dev_vnode_ops),
            .dev_kind = .console,
        };
        ptmx_node = .{ .vnode = Vnode.init(.char_dev, 0o666, &ptmx_ops), .dev_kind = .ptmx };
        pts_node = .{ .vnode = Vnode.init(.directory, 0o755, &dev_vnode_ops), .dev_kind = .pts };
        tty_node = .{
            .vnode = Vnode.init(.char_dev, 0o666, &tty_ops),
            .dev_kind = .console,
        };
        null_node = .{
            .vnode = Vnode.init(.char_dev, 0o666, &dev_vnode_ops),
            .dev_kind = .null_dev,
        };
        zero_node = .{
            .vnode = Vnode.init(.char_dev, 0o666, &dev_vnode_ops),
            .dev_kind = .zero_dev,
        };
        random_node = .{ .vnode = Vnode.init(.char_dev, 0o444, &random_ops), .dev_kind = .random };
        urandom_node = .{ .vnode = Vnode.init(.char_dev, 0o444, &random_ops), .dev_kind = .random };
        kmsg_node = .{ .vnode = Vnode.init(.char_dev, 0o600, &kmsg_ops), .dev_kind = .kmsg };
        rtc_node = .{ .vnode = Vnode.init(.char_dev, 0o444, &rtc_ops), .dev_kind = .rtc };
        rtc0_node = .{ .vnode = Vnode.init(.char_dev, 0o444, &rtc_ops), .dev_kind = .rtc };
        terminals = bindings;
    }
    root_node.vnode.retain();
    return &root_node.vnode;
}

/// The null and zero devices can repeat a read after a competing pipe
/// writer takes the last space. No device cursor or input is lost.
pub fn isNullOrZero(node: *const Vnode) bool {
    return node == &null_node.vnode or node == &zero_node.vnode;
}

/// Both clock paths refer to the same read-only device.
pub fn isRtc(v: *const Vnode) bool {
    return v.ops == &rtc_ops;
}

/// Identify the shared serial console without casting arbitrary device nodes.
pub fn isConsole(v: *const Vnode) bool {
    return v == &console_node.vnode or v == &tty_node.vnode;
}

fn devPoll(v: *Vnode, waiter: ?*Waiter) u16 {
    if (DevNode.fromVnode(v).dev_kind == .random) return entropy.poll(waiter);
    if (isConsole(v)) return terminals.?.poll(waiter);
    if (isRtc(v)) return 0;
    const posix = @import("cater_abi").posix;
    return posix.POLLIN | posix.POLLOUT;
}

fn devRead(v: *Vnode, buf: []u8, nonblocking: bool) VfsError!usize {
    const dev = DevNode.fromVnode(v);
    if (buf.len == 0) return 0;

    return switch (dev.dev_kind) {
        .root_dir, .pts => error.IsADirectory,
        .ptmx, .rtc, .kmsg => unreachable,
        .null_dev => 0,
        .random => entropy.read(buf, if (nonblocking) .nonblocking else .stream) catch |err| switch (err) {
            error.NoDevice => return error.IoError,
            else => |e| return e,
        },
        .zero_dev => {
            @memset(buf, 0);
            return buf.len;
        },
        .console => terminals.?.read(buf, nonblocking),
    };
}

fn devWrite(v: *Vnode, _: u64, data: []const u8) VfsError!usize {
    const dev = DevNode.fromVnode(v);
    return switch (dev.dev_kind) {
        .root_dir, .pts => error.IsADirectory,
        .ptmx, .rtc, .kmsg => unreachable,
        .null_dev, .zero_dev => data.len,
        .random => error.PermissionDenied,
        .console => terminals.?.write(data),
    };
}

const Device = struct {
    name: []const u8,
    node: *DevNode,

    fn present(self: Device) bool {
        return switch (self.node.dev_kind) {
            .random => entropy.present(),
            .rtc => @import("../drivers/system/clock.zig").present(),
            else => true,
        };
    }

    fn entry(self: Device) DirEntry {
        return DirEntry.init(self.node.vnode.ino, self.node.vnode.kind, self.name);
    }
};

// Lookup, directory enumeration and descriptor links must agree on the
// name of a vnode even when two devices share their implementation.
const devices = [_]Device{
    .{ .name = "console", .node = &console_node },
    .{ .name = "null", .node = &null_node },
    .{ .name = "zero", .node = &zero_node },
    .{ .name = "tty", .node = &tty_node },
    .{ .name = "ptmx", .node = &ptmx_node },
    .{ .name = "pts", .node = &pts_node },
    .{ .name = "random", .node = &random_node },
    .{ .name = "urandom", .node = &urandom_node },
    .{ .name = "rtc", .node = &rtc_node },
    .{ .name = "rtc0", .node = &rtc0_node },
    .{ .name = "kmsg", .node = &kmsg_node },
};

fn devParent(v: *Vnode, entry: ?*DirEntry) VfsError!*Vnode {
    for (devices) |dev| {
        if (&dev.node.vnode != v) continue;
        if (entry) |out| out.* = dev.entry();
        root_node.vnode.retain();
        return &root_node.vnode;
    }
    return error.NotFound;
}

// /dev/log is optional. Give each successful bind a fresh inode even
// when userspace still holds the old socket or a reference to its name.
const SocketName = struct {
    var lock = @import("../core/sync/spinlock.zig").IrqSpinLock.init(.object_handle);
    var current: ?*Vnode = null;
    const ops = VnodeOps{
        .parent = parent,
        .stat = devStat,
        .destroy = destroy,
    };

    fn destroy(node: *Vnode) void {
        @import("../memory/slab.zig").allocator().destroy(node);
    }

    fn parent(node: *Vnode, entry: ?*DirEntry) VfsError!*Vnode {
        const guard = lock.lock();
        defer lock.unlock(guard);
        if (current != node) return error.NotFound;
        if (entry) |out| out.* = DirEntry.init(node.ino, .socket, "log");
        root_node.vnode.retain();
        return &root_node.vnode;
    }

    fn lookup() VfsError!*Vnode {
        const guard = lock.lock();
        defer lock.unlock(guard);
        const node = current orelse return error.NotFound;
        node.retain();
        return node;
    }

    fn remove(ino: ?u64, directory: bool) VfsError!void {
        const node = blk: {
            const guard = lock.lock();
            defer lock.unlock(guard);
            const found = current orelse return error.NotFound;
            if (ino) |expected| if (expected != found.ino) return error.NotFound;
            if (directory) return error.NotADirectory;
            current = null;
            break :blk found;
        };
        node.release();
    }

    fn currentEntry() ?DirEntry {
        const guard = lock.lock();
        defer lock.unlock(guard);
        const found = current orelse return null;
        return DirEntry.init(found.ino, .socket, "log");
    }
};

fn socketName(dir: *Vnode, name: []const u8) bool {
    return dir == &root_node.vnode and mem.eql(u8, name, "log");
}

fn createSocket(dir: *Vnode, name: []const u8, mode: u32) VfsError!*Vnode {
    if (!socketName(dir, name)) return error.ReadOnlyFs;
    const node = try @import("../memory/slab.zig").allocator().create(Vnode);
    node.* = Vnode.init(.socket, mode, &SocketName.ops);
    errdefer node.release();
    const guard = SocketName.lock.lock();
    defer SocketName.lock.unlock(guard);
    if (SocketName.current != null) return error.AlreadyExists;
    SocketName.current = node;
    node.retain();
    return node;
}

fn unlink(dir: *Vnode, name: []const u8, directory: bool) VfsError!void {
    if (!socketName(dir, name)) return error.ReadOnlyFs;
    try SocketName.remove(null, directory);
}

fn unlinkSocket(dir: *Vnode, name: []const u8, ino: u64) VfsError!void {
    if (!socketName(dir, name)) return error.NotFound;
    try SocketName.remove(ino, false);
}

fn devLookup(dir: *Vnode, name: []const u8) VfsError!*Vnode {
    if (socketName(dir, name)) return SocketName.lookup();
    if (dir == &pts_node.vnode) return terminals.?.lookup(name);
    if (dir != &root_node.vnode) return error.NotADirectory;
    for (devices) |dev| {
        if (!mem.eql(u8, name, dev.name) or !dev.present()) continue;
        dev.node.vnode.retain();
        return &dev.node.vnode;
    }
    return error.NotFound;
}

fn devReaddir(dir: *Vnode, index: usize) VfsError!?DirEntry {
    if (dir == &pts_node.vnode) return terminals.?.readdir(index);
    if (dir != &root_node.vnode) return error.NotADirectory;
    var i = index;
    for (devices) |dev| {
        if (!dev.present()) continue;
        if (i == 0) return dev.entry();
        i -= 1;
    }
    return if (i == 0) SocketName.currentEntry() else null;
}

fn devStat(v: *Vnode) NodeStat {
    return .{
        .ino = v.ino,
        .kind = v.kind,
        .mode = v.mode,
        .size = 0,
    };
}

fn devDestroyNoop(_: *Vnode) void {}
