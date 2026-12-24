//! Layer 3 read-only procfs. Each open description owns immutable directory
//! numbers or file bytes. Lookups always revalidate the live task. Only a
//! short-lived fd lookup pins a description, never an open proc directory.

const std = @import("std");
const abi = @import("cater_abi").posix;
const allocator = @import("../../memory/slab.zig").allocator;
const notify = @import("../vfs/notify.zig");
const EventFile = @import("../events/file.zig").EventFile;
const EventPoll = @import("../events/poll.zig").EventPoll;
const mount = @import("../vfs/mount.zig");
const v = @import("../vfs/vnode.zig");
const records = @import("records.zig");
const percpu = @import("../../core/percpu.zig");
const monitor = @import("cater_abi").native.monitor;
const system = @import("system.zig");
const locks = @import("locks.zig");

const Vnode = v.Vnode;
const Error = v.VfsError;
const Writer = std.Io.Writer;

/// Bind typed snapshot sources once at mount assembly. Vnodes never own a
/// process, terminal or network stack. The providers retain live resources
/// only while copying their data or following a link.
pub fn FileSystem(comptime tasks: type, comptime links: type, comptime sources: struct {
    terminal_number: tasks.TerminalNumber,
    read_system: fn (*monitor.System, []monitor.Cpu) usize,
    read_links: fn (*links.Snapshot) void,
}) type {
    return struct {
        const Key = @import("key.zig").KeyFor(tasks.max_fds);
        const network = @import("network.zig").Renderer(links.Row);

        fn subject(key: Key) tasks.Subject {
            return .{ .pid = key.pid, .tid = key.tid };
        }

        fn taskKey(target: tasks.Subject) Key {
            return .{ .kind = if (target.tid == 0) .process else .thread, .pid = target.pid, .tid = target.tid };
        }

        const ops = v.VnodeOps{
            .open_instance = open,
            .lookup = lookup,
            .parent = parent,
            .readdir = readdir,
            .readlink = readlink,
            .follow = follow,
            .read = read,
            .stat = stat,
            .destroy = destroy,
        };

        const Node = struct {
            vnode: Vnode,
            key: Key,
            numbers: [tasks.capacity]u32 = undefined,
            count: usize = 0,
            descriptor: ?tasks.Descriptor = null,
            data: ?[]u8 = null,
            length: usize = 0,

            fn from(node: *Vnode) *Node {
                std.debug.assert(node.ops == &ops);
                return @fieldParentPtr("vnode", node);
            }

            fn create(key: Key) Error!*Node {
                const kind = key.kind.typeOf();
                const mode: u32 = switch (kind) {
                    .directory => 0o555,
                    .symlink => 0o777,
                    .file => 0o444,
                    else => unreachable,
                };
                const node = try allocator().create(Node);
                node.* = .{
                    .vnode = .{ .ino = key.inode(), .kind = kind, .mode = mode, .ops = &ops },
                    .key = key,
                };
                return node;
            }
        };

        /// Return a retained root for the immutable mount table.
        pub fn root() Error!*Vnode {
            return &(try Node.create(.{})).vnode;
        }

        fn destroy(node: *Vnode) void {
            const self = Node.from(node);
            if (self.descriptor) |desc| desc.file.release();
            if (self.data) |data| allocator().free(data);
            allocator().destroy(self);
        }

        fn stat(node: *Vnode) v.NodeStat {
            return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = Node.from(node).length };
        }

        fn parent(node: *Vnode, entry: ?*v.DirEntry) Error!*Vnode {
            const key = Node.from(node).key;
            const up = key.parent() orelse return error.NotFound;
            if (entry) |out| out.* = key.entry();
            return &(try Node.create(up)).vnode;
        }

        fn lookup(dir: *Vnode, name: []const u8) Error!*Vnode {
            const key = Node.from(dir).key.lookup(name) orelse return error.NotFound;
            if (key.kind == .process) return &(try Node.create(taskKey(try tasks.numeric(key.pid)))).vnode;
            try tasks.check(subject(key));
            const node = try Node.create(key);
            errdefer node.vnode.release();
            if (key.kind == .descriptor or key.kind == .descriptor_info)
                node.descriptor = try tasks.descriptor(subject(key), key.fd);
            return &node.vnode;
        }

        fn readdir(dir: *Vnode, index: usize) Error!?v.DirEntry {
            const self = Node.from(dir);
            const fixed = self.key.kind.fixed();
            if (index < fixed.len) return self.key.child(fixed[index]).entry();
            const i = index - fixed.len;
            if (i >= self.count) return null;
            const key = self.key.member(self.numbers[i]) orelse return error.IoError;
            return key.entry();
        }

        fn open(node: *Vnode, flags: u32) Error!*Vnode {
            if (flags & (abi.O_ACCMODE | abi.O_TRUNC) != abi.O_RDONLY) return error.ReadOnlyFs;
            const path = Node.from(node);
            if (path.key.kind == .kmsg) return @import("../vfs/log_stream.zig").Stream.procFile(node, flags);
            if (path.data != null) {
                // Reopening our own retained snapshot through a descriptor link
                // starts a new cursor over precisely the bytes that were opened.
                node.retain();
                return node;
            }
            const self = try Node.create(path.key);
            errdefer self.vnode.release();
            if (node.kind == .directory) {
                self.count = switch (path.key.kind) {
                    .root => try tasks.members(subject(path.key), .processes, &self.numbers),
                    .task => try tasks.members(subject(path.key), .threads, &self.numbers),
                    .fd, .fdinfo => try tasks.members(subject(path.key), .descriptors, &self.numbers),
                    else => blk: {
                        try tasks.check(subject(path.key));
                        break :blk 0;
                    },
                };
            } else if (self.key.kind == .cmdline) {
                const image = try tasks.imageFor(subject(self.key));
                defer if (image) |owner| owner.release();
                const bytes = if (image) |owner| if (owner.program) |program| program.command else "" else "";
                self.data = try allocator().dupe(u8, bytes);
                self.length = bytes.len;
            } else {
                // A processor list may exceed a page on a large machine. Include
                // space for complete 64-bit counters rather than truncating rows.
                const capacity: usize = switch (self.key.kind) {
                    .dev, .route, .arp, .if_inet6, .ipv6_route => network.capacity,
                    .system_stat, .cpuinfo => @max(2048, 512 + 144 * percpu.totalCount()),
                    .interrupts => system.interruptCapacity(percpu.totalCount()),
                    .locks => locks.capacity,
                    .descriptor_info => blk: {
                        const descriptor = path.descriptor orelse return error.NotFound;
                        break :blk if (notify.Instance.fromNode(descriptor.file.vnode) != null)
                            2048 + 96 * notify.watches
                        else
                            2048;
                    },
                    else => 2048,
                };
                const storage = try allocator().alloc(u8, capacity);
                self.data = storage;
                var writer: Writer = .fixed(storage);
                render(path, &writer) catch |err| return switch (err) {
                    error.WriteFailed => error.NoSpace,
                    else => |other| other,
                };
                self.length = writer.buffered().len;
            }
            return &self.vnode;
        }

        fn read(node: *Vnode, offset: u64, buf: []u8) Error!usize {
            const self = Node.from(node);
            if (offset >= self.length) return 0;
            const n = @min(self.length - offset, buf.len);
            @memcpy(buf[0..n], self.data.?[offset..][0..n]);
            return n;
        }

        noinline fn renderSystem(key: Key, w: *Writer) (Error || Writer.Error)!void {
            const count = switch (key.kind) {
                .system_stat, .interrupts, .cpuinfo => percpu.totalCount(),
                else => 0,
            };
            // The complete row set is too large for the kernel stack.
            const rows = try allocator().alloc(monitor.Cpu, count);
            defer allocator().free(rows);
            var info: monitor.System = undefined;
            const n = sources.read_system(&info, rows);
            switch (key.kind) {
                .system_stat => try system.stat(w, &info, rows[0..n], @import("../../core/time.zig").epochUs() / 1_000_000),
                .interrupts => {
                    try system.interrupts(w, rows[0..n]);
                    var index: u64 = 0;
                    while (@import("../../drivers/irq/platform.zig").info(index)) |route| : (index += 1)
                        try system.interruptLine(w, rows[0..n], route);
                },
                .meminfo => try system.meminfo(w, &info),
                .loadavg => try system.loadavg(w, &info),
                .uptime => try system.uptime(w, &info),
                .cpuinfo => for (rows[0..n]) |cpu| {
                    try system.processor(w, cpu.id, percpu.byId(cpu.id).arch_id, @import("../../hal/hal.zig").machine_name, @import("../../core/time.zig").frequencyHz());
                },
                else => unreachable,
            }
        }

        noinline fn renderNetwork(key: Key, w: *Writer) Writer.Error!void {
            var sample: links.Snapshot = .{};
            sources.read_links(&sample);
            try network.render(key.kind, w, sample.items());
        }

        fn render(path: *const Node, w: *Writer) (Error || Writer.Error)!void {
            const key = path.key;
            switch (key.kind) {
                .system_stat, .interrupts, .cpuinfo, .uptime, .meminfo, .loadavg => try renderSystem(key, w),
                .dev, .route, .arp, .if_inet6, .ipv6_route => try renderNetwork(key, w),
                .locks => try locks.render(allocator(), w),
                .version => {
                    const kernel = @import("../../core/identity.zig");
                    try w.writeAll(kernel.description ++ " " ++ kernel.release ++ " (" ++ @import("../../hal/hal.zig").machine_name ++ ")\n");
                },
                .comm, .stat, .statm, .status => {
                    const value = try tasks.sample(subject(key), records.Sample, sources.terminal_number);
                    switch (key.kind) {
                        .comm => try w.print("{s}\n", .{value.comm()}),
                        .stat => try value.stat(w),
                        .statm => try value.statm(w),
                        .status => try value.status(w),
                        else => unreachable,
                    }
                },
                .descriptor_info => {
                    const desc = path.descriptor orelse return error.NotFound;
                    var flags = desc.file.statusFlags();
                    if (desc.cloexec) flags |= abi.O_CLOEXEC;
                    try w.print("pos:\t{d}\nflags:\t0{o:0>7}\nino:\t{d}\n", .{ desc.file.cursorPosition(), flags, desc.file.vnode.ino });
                    if (notify.Instance.fromNode(desc.file.vnode)) |queue| try renderWatches(w, queue);
                    if (@import("../vfs/pipe.zig").snapshot(desc.file.vnode)) |info|
                        try w.print("pipe-bytes:\t{d}\npipe-size:\t{d}\n", .{ info.bytes, info.capacity });
                },
                .limits => try (try tasks.limits(subject(key), records.Limits)).write(w),
                else => return error.NotFound,
            }
        }

        // Format after releasing the queue lock. The watch table and byte
        // count describe the same instant even if another task removes a watch.
        noinline fn renderWatches(w: *Writer, queue: *notify.Instance) Writer.Error!void {
            var snap: notify.Snapshot = .{};
            queue.collect(&snap);
            try w.print("inotify-bytes:\t{d}\n", .{snap.bytes});
            for (snap.entries[0..snap.count]) |item| {
                try w.print("inotify wd:{x} ino:{x} sdev:0 mask:{x} ignored_mask:0\n", .{
                    @as(u32, @intCast(item.wd)), item.ino, item.mask,
                });
            }
        }

        fn selfKey(thread: bool) Error!Key {
            return taskKey(try tasks.current(thread));
        }

        fn follow(node: *Vnode) Error!*Vnode {
            const path = Node.from(node);
            const key = path.key;
            switch (key.kind) {
                .self_link, .thread_self => return &(try Node.create(try selfKey(key.kind == .thread_self))).vnode,
                .cwd => return try tasks.cwd(subject(key)) orelse return mount.resolve(null, "/"),
                .exe => {
                    const image = try tasks.imageFor(subject(key)) orelse return error.NotFound;
                    defer image.release();
                    const program = image.program orelse return error.NotFound;
                    program.executable.retain();
                    return program.executable;
                },
                .descriptor => {
                    const target = path.descriptor.?.file.vnode;
                    target.retain();
                    return target;
                },
                else => return error.InvalidPath,
            }
        }

        fn readlink(node: *Vnode, buf: []u8) Error![]const u8 {
            const path = Node.from(node);
            switch (path.key.kind) {
                .self_link => return std.fmt.bufPrint(buf, "{d}", .{(try selfKey(false)).pid}) catch error.NameTooLong,
                .thread_self => {
                    const here = try selfKey(true);
                    return std.fmt.bufPrint(buf, "{d}/task/{d}", .{ here.pid, here.tid }) catch error.NameTooLong;
                },
                .descriptor => {
                    const file = path.descriptor.?.file;
                    const target = file.vnode;
                    switch (target.kind) {
                        .socket, .fifo => {
                            const label = if (target.kind == .fifo) "pipe" else "socket";
                            return std.fmt.bufPrint(buf, "{s}:[{d}]", .{ label, target.ino }) catch error.NameTooLong;
                        },
                        .anonymous => {
                            if (notify.Instance.fromNode(file.vnode) != null)
                                return std.fmt.bufPrint(buf, "anon_inode:inotify", .{}) catch error.NameTooLong;
                            const name = if (EventFile.fromFile(file)) |event| event.label() else if (EventPoll.fromFile(file) != null)
                                "eventpoll"
                            else if (tasks.isSignalFile(file)) "signalfd" else "unknown";
                            return std.fmt.bufPrint(buf, "anon_inode:[{s}]", .{name}) catch error.NameTooLong;
                        },
                        else => {},
                    }
                },
                else => {},
            }
            const target = try follow(node);
            defer target.release();
            return mount.pathOf(target, buf);
        }
    };
}
