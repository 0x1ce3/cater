//! Layer 3 device filesystem. The BSP initializes node identities once.
//! Devices synchronize their own data and readiness notifications.
//!
//! Exposes core pseudo-devices and hardware console endpoints:
//!   - `/dev/console`: PLIC interrupt-driven NS16550A RX + dual serial/Flanterm TX
//!   - `/dev/null`:    Bit-bucket sink (writes succeed, reads return immediate EOF)
//!   - `/dev/zero`:    Infinite zero byte source
//!   - `/dev/random` and `/dev/urandom` share the optional entropy device.

const std = @import("std");
const mem = std.mem;
const ns16550a = @import("../../drivers/serial/ns16550a.zig");
const log = @import("../../ke/log.zig");
const vnode_mod = @import("vnode.zig");
const entropy = @import("../entropy.zig");

const Vnode = vnode_mod.Vnode;
const VnodeOps = vnode_mod.VnodeOps;
const VfsError = vnode_mod.VfsError;
const DirEntry = vnode_mod.DirEntry;
const NodeStat = vnode_mod.NodeStat;

const DevKind = enum {
    root_dir,
    console,
    null_dev,
    zero_dev,
    random,
};

const DevNode = struct {
    vnode: Vnode,
    dev_kind: DevKind,

    fn fromVnode(v: *Vnode) *DevNode {
        return @fieldParentPtr("vnode", v);
    }
};

const dev_vnode_ops = VnodeOps{
    .read_stream = devRead,
    .poll = devPoll,
    .write = devWrite,
    .lookup = devLookup,
    .readdir = devReaddir,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

const random_ops = VnodeOps{
    .read_stream = devRead,
    .poll = devPoll,
    .stat = devStat,
    .destroy = devDestroyNoop,
};

var root_node: DevNode = undefined;
var console_node: DevNode = undefined;
var null_node: DevNode = undefined;
var zero_node: DevNode = undefined;
var random_node: DevNode = undefined;
var urandom_node: DevNode = undefined;
var devfs_initialized: bool = false;

/// Initializes and returns the singleton `/dev` root directory `Vnode`.
pub fn rootVnode() *Vnode {
    if (!devfs_initialized) {
        root_node = .{
            .vnode = Vnode.init(.directory, 0o755, &dev_vnode_ops),
            .dev_kind = .root_dir,
        };
        console_node = .{
            .vnode = Vnode.init(.char_dev, 0o666, &dev_vnode_ops),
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
        devfs_initialized = true;
    }
    root_node.vnode.retain();
    return &root_node.vnode;
}

/// Identify the shared serial console without casting arbitrary device nodes.
pub fn isConsole(v: *const Vnode) bool {
    return v == &console_node.vnode;
}

fn devPoll(v: *Vnode, waiter: ?*@import("../../ke/sync/io_wait.zig").Waiter) u16 {
    if (DevNode.fromVnode(v).dev_kind == .random) return entropy.poll(waiter);
    if (waiter) |w| {
        if (DevNode.fromVnode(v).dev_kind == .console) w.watch(&ns16550a.primary);
    }
    const posix = @import("../../abi/posix.zig");
    if (DevNode.fromVnode(v).dev_kind == .console and !ns16550a.primary.readable()) return posix.POLLOUT;
    return posix.POLLIN | posix.POLLOUT;
}

fn devRead(v: *Vnode, buf: []u8, nonblocking: bool) VfsError!usize {
    const dev = DevNode.fromVnode(v);
    if (buf.len == 0) return 0;

    return switch (dev.dev_kind) {
        .root_dir => error.IsADirectory,
        .null_dev => 0,
        .random => entropy.read(buf, if (nonblocking) .nonblocking else .stream) catch |err| switch (err) {
            error.NoDevice => return error.IoError,
            else => |e| return e,
        },
        .zero_dev => {
            @memset(buf, 0);
            return buf.len;
        },
        .console => {
            // Block until at least one RX byte arrives, then greedily drain any queued burst.
            buf[0] = if (nonblocking)
                ns16550a.primary.tryReadByte() orelse return error.WouldBlock
            else
                try ns16550a.primary.readByteBlocking();
            var count: usize = 1;
            while (count < buf.len) {
                if (ns16550a.primary.tryReadByte()) |b| {
                    buf[count] = b;
                    count += 1;
                } else {
                    break;
                }
            }
            return count;
        },
    };
}

fn devWrite(v: *Vnode, _: u64, data: []const u8) VfsError!usize {
    const dev = DevNode.fromVnode(v);
    return switch (dev.dev_kind) {
        .root_dir => error.IsADirectory,
        .null_dev, .zero_dev => data.len,
        .random => error.PermissionDenied,
        .console => {
            log.writeUserConsole(data);
            return data.len;
        },
    };
}

fn devLookup(dir_v: *Vnode, name: []const u8) VfsError!*Vnode {
    const dev = DevNode.fromVnode(dir_v);
    if (dev.dev_kind != .root_dir) return error.NotADirectory;

    const target: *DevNode = if (mem.eql(u8, name, "console"))
        &console_node
    else if (mem.eql(u8, name, "null"))
        &null_node
    else if (mem.eql(u8, name, "zero"))
        &zero_node
    else if (mem.eql(u8, name, "random") and entropy.present())
        &random_node
    else if (mem.eql(u8, name, "urandom") and entropy.present())
        &urandom_node
    else
        return error.NotFound;

    target.vnode.retain();
    return &target.vnode;
}

fn devReaddir(dir_v: *Vnode, index: usize) VfsError!?DirEntry {
    const dev = DevNode.fromVnode(dir_v);
    if (dev.dev_kind != .root_dir) return error.NotADirectory;

    return switch (index) {
        0 => DirEntry.init(console_node.vnode.ino, .char_dev, "console"),
        1 => DirEntry.init(null_node.vnode.ino, .char_dev, "null"),
        2 => DirEntry.init(zero_node.vnode.ino, .char_dev, "zero"),
        3 => if (entropy.present()) DirEntry.init(random_node.vnode.ino, .char_dev, "random") else null,
        4 => if (entropy.present()) DirEntry.init(urandom_node.vnode.ino, .char_dev, "urandom") else null,
        else => null,
    };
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
