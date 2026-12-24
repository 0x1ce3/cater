//! Layer 3 Unix98 pseudoterminals. The lifecycle lock owns the numbered
//! directory, both data paths and session changes. A retained path or
//! endpoint excludes slot reuse. Only the last master reference hangs up.

const std = @import("std");
const p = @import("cater_abi").posix;
const tty = p.tty;
const io_wait = @import("../core/sched/io_wait.zig");
const proc = @import("../process/process.zig");
const lock = proc.lifecycleLock;
const slab = @import("../memory/slab.zig");
const nodes = @import("../fs/vfs/vnode.zig");
const Vnode = nodes.Vnode;
const Error = nodes.VfsError;
const Entry = nodes.DirEntry;
const Terminal = @import("terminal.zig").Terminal;
const Output = @import("output.zig").Output;

const native = @import("cater_abi").native;
const capacity = native.terminal_capacity - 1;
var slots: [capacity]Pair = @splat(.{});

const Pair = struct {
    term: Terminal = .{},
    out: Output = .{},
    path: Vnode = undefined,
    directory: *Vnode = undefined,
    index: u32 = 0,
    initialized: bool = false,
    locked: bool = true,
    opened: bool = false,
    slaves: usize = 0,

    fn published(self: *const Pair) bool {
        return self.initialized and !self.out.closed;
    }

    fn unused(self: *const Pair) bool {
        // A concurrent path walk retains the old inode even after unlink.
        return !self.initialized or (self.out.closed and self.slaves == 0 and self.path.ref_count.load(.acquire) == 1);
    }

    fn start(self: *Pair, index: u32, directory: *Vnode) void {
        std.debug.assert(self.unused() and self.term.control.session == 0);
        self.path = Vnode.init(.char_dev, 0o620, &slave_path_ops);
        self.index = index;
        self.directory = directory;
        self.initialized = true;
        self.locked = true;
        self.opened = false;
        self.term.transport = &self.out;
        self.term.exclusive = false;
        self.term.mode = .{};
        self.term.mode.iflag |= tty.IXON;
        self.term.window = .{ .rows = 0, .cols = 0 };
        // Reset indices in place. The rings together exceed 12 KiB.
        self.term.input.flush();
        self.out.closed = false;
        self.out.stopped = false;
        self.out.setPacket(false);
        self.out.flush(false, true);
    }

    fn entry(self: *const Pair) Entry {
        var buf: [10]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "{d}", .{self.index}) catch unreachable;
        return Entry.init(self.path.ino, .char_dev, name);
    }

    fn attach(self: *Pair, endpoint: *Endpoint, path: *Vnode, flags: u32) Error!*Vnode {
        if (!self.published() or self.locked) return error.IoError;
        if (self.term.exclusive) return error.Busy;
        if (proc.current()) |caller| self.term.openedLocked(caller, flags);
        const first = self.slaves == 0;
        self.opened = true;
        self.slaves += 1;
        if (first) io_wait.notifyEvents(&self.out, p.POLLOUT);
        return endpoint.init(self, path, false);
    }

    fn disconnected(self: *const Pair) bool {
        return self.opened and self.slaves == 0;
    }

    fn writable(self: *const Pair) bool {
        const modes = &self.term.mode;
        // Reserve the maximum rendering of one erase before committing
        // input. Raw, echo-free writes can use the whole input ring.
        if (modes.lflag & (tty.ECHO | tty.ECHONL) != 0 and self.out.free() < 96) return false;
        return self.term.input.writable(modes);
    }

    fn masterEvents(self: *const Pair) u16 {
        var events = self.out.events();
        if (self.disconnected()) events |= p.POLLHUP;
        if (self.writable()) events |= p.POLLOUT;
        return events;
    }
};

const slave_path_ops = nodes.VnodeOps{
    .open_instance = openSlave,
    .parent = slaveParent,
    .stat = stat,
    .destroy = unreachableDestroy,
};

fn unreachableDestroy(_: *Vnode) void {
    // Each path has a permanent slot reference.
    unreachable;
}

fn stat(node: *Vnode) nodes.NodeStat {
    return .{ .ino = node.ino, .kind = node.kind, .mode = node.mode, .size = 0 };
}

fn slaveParent(node: *Vnode, name: ?*Entry) Error!*Vnode {
    const pair: *Pair = @fieldParentPtr("path", node);
    if (name) |out| out.* = pair.entry();
    pair.directory.retain();
    return pair.directory;
}

/// Look up a canonical decimal index while pinning its generation.
pub fn lookup(name: []const u8) Error!*Vnode {
    if (name.len == 0 or (name.len > 1 and name[0] == '0')) return error.NotFound;
    for (name) |c| if (!std.ascii.isDigit(c)) return error.NotFound;
    const id = std.fmt.parseInt(usize, name, 10) catch return error.NotFound;
    if (id >= capacity) return error.NotFound;
    const guard = lock().lock();
    defer lock().unlock(guard);
    const pair = &slots[id];
    if (!pair.published()) return error.NotFound;
    pair.path.retain();
    return &pair.path;
}

/// Emit only active slave paths, in numerical order.
pub fn readdir(index: usize) ?Entry {
    const guard = lock().lock();
    defer lock().unlock(guard);
    var remaining = index;
    for (&slots) |*pair| {
        if (!pair.published()) continue;
        if (remaining == 0) return pair.entry();
        remaining -= 1;
    }
    return null;
}

const Endpoint = struct {
    node: Vnode,
    pair: *Pair,
    path: *Vnode,
    master: bool,

    fn from(node: *Vnode) *Endpoint {
        std.debug.assert(node.ops == &endpoint_ops);
        return @fieldParentPtr("node", node);
    }

    fn init(self: *Endpoint, pair: *Pair, path: *Vnode, master: bool) *Vnode {
        self.* = .{
            .node = Vnode.init(.char_dev, path.mode, &endpoint_ops),
            .pair = pair,
            .path = path,
            .master = master,
        };
        self.node.ino = path.ino;
        path.retain();
        return &self.node;
    }
};

const endpoint_ops = nodes.VnodeOps{
    .open_instance = reopenEndpoint,
    .parent = parent,
    .read_stream = read,
    .write_stream = write,
    .poll = poll,
    .stat = stat,
    .destroy = close,
};

// A procfs descriptor link points at the live endpoint. A new open must
// still go through the original device, including PTMX allocation, slave
// exclusivity and the caller's current /dev/tty association.
fn reopenEndpoint(node: *Vnode, flags: u32) Error!*Vnode {
    const path = Endpoint.from(node).path;
    return path.ops.open_instance.?(path, flags);
}

fn parent(node: *Vnode, name: ?*Entry) Error!*Vnode {
    const path = Endpoint.from(node).path;
    return path.ops.parent.?(path, name);
}

/// Each successful open of the multiplexer allocates one locked slave.
pub fn openMaster(path: *Vnode, directory: *Vnode) Error!*Vnode {
    const endpoint = try slab.allocator().create(Endpoint);
    errdefer slab.allocator().destroy(endpoint);
    const guard = lock().lock();
    defer lock().unlock(guard);
    for (&slots, 0..) |*pair, i| {
        if (!pair.unused()) continue;
        pair.start(@intCast(i), directory);
        return endpoint.init(pair, path, true);
    }
    return error.NoSpace;
}

fn openSlave(path: *Vnode, flags: u32) Error!*Vnode {
    const endpoint = try slab.allocator().create(Endpoint);
    errdefer slab.allocator().destroy(endpoint);
    const pair: *Pair = @fieldParentPtr("path", path);
    const guard = lock().lock();
    defer lock().unlock(guard);
    return pair.attach(endpoint, path, flags);
}

/// Resolve /dev/tty once. Later session changes never redirect an open fd.
pub fn openAlias(alias: *Vnode, flags: u32) Error!*Vnode {
    const caller = proc.current() orelse return error.NoTerminal;
    const guard = lock().lock();
    defer lock().unlock(guard);
    const term = Terminal.fromControlLocked(caller.controlling_tty orelse return error.NoTerminal);
    if (!term.associatedLocked(caller)) return error.NoTerminal;
    if (term.transport == null) {
        alias.retain();
        return alias;
    }
    const pair: *Pair = @fieldParentPtr("term", term);
    const endpoint = try slab.allocator().create(Endpoint);
    errdefer slab.allocator().destroy(endpoint);
    return pair.attach(endpoint, alias, flags | p.O_NOCTTY);
}

fn close(node: *Vnode) void {
    const endpoint = Endpoint.from(node);
    const pair = endpoint.pair;
    const guard = lock().lock();
    if (endpoint.master) {
        pair.out.closed = true;
        pair.term.releaseLocked();
        io_wait.notify(&pair.term.input);
    } else {
        std.debug.assert(pair.slaves != 0);
        pair.slaves -= 1;
        if (pair.slaves == 0) io_wait.notifyEvents(&pair.out, p.POLLHUP);
    }
    lock().unlock(guard);
    endpoint.path.release();
    slab.allocator().destroy(endpoint);
}

fn poll(node: *Vnode, waiter: ?*io_wait.Waiter) u16 {
    const endpoint = Endpoint.from(node);
    const pair = endpoint.pair;
    if (!endpoint.master) return pair.term.poll(waiter);
    if (waiter) |w| w.watch(&pair.out);
    const guard = lock().lock();
    defer lock().unlock(guard);
    return pair.masterEvents();
}

fn read(node: *Vnode, buf: []u8, nonblocking: bool) Error!usize {
    const endpoint = Endpoint.from(node);
    const pair = endpoint.pair;
    if (!endpoint.master) return pair.term.read(buf, nonblocking);
    if (buf.len == 0) return 0;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&pair.out);
        defer waiter.cancel();
        {
            const guard = lock().lock();
            defer lock().unlock(guard);
            const before = pair.out.count;
            const n = pair.out.take(buf);
            if (n > 0) {
                if (before != pair.out.count) {
                    io_wait.notifyEvents(&pair.term.input, p.POLLOUT);
                    // Input echo can be waiting for output space as well.
                    io_wait.notifyEvents(&pair.out, p.POLLOUT);
                }
                return n;
            }
            if (pair.disconnected()) return error.IoError;
            if (nonblocking) return error.WouldBlock;
        }
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
}

fn feed(pair: *Pair, data: []const u8) usize {
    const term = &pair.term;
    const out = &pair.out;
    const modes = &term.mode;
    var n: usize = 0;
    var wake = false;
    var scratch: [96]u8 = undefined;
    const before = out.count;
    const control = out.control;
    const stopped = out.stopped;
    const writable = pair.writable();
    while (n < data.len) : (n += 1) {
        // Flow control consumes no input or echo space. Process it before
        // ordinary capacity checks so a full terminal can always resume.
        const c = if (modes.iflag & tty.ISTRIP != 0) data[n] & 127 else data[n];
        if (modes.iflag & tty.IXON != 0 and !term.input.literal) {
            if (modes.matches(tty.VSTOP, c) or modes.matches(tty.VSTART, c)) {
                out.stop(modes.matches(tty.VSTOP, c));
                continue;
            }
        }
        if (!pair.writable() and !term.input.flushes(modes, c)) break;
        const effect = term.receiveLocked(c);
        if (effect.signal != 0 and modes.lflag & tty.NOFLSH == 0) {
            out.flush(true, true);
            term.generation +%= 1;
        }
        const echo = effect.render(&scratch);
        const emitted = out.append(echo, modes.expandNewline());
        std.debug.assert(emitted == echo.len);
        wake = wake or effect.wake or effect.signal != 0;
    }
    if (wake or stopped != out.stopped or out.count < before) {
        var events: u16 = if (term.input.readable(modes)) p.POLLIN else 0;
        if (!out.stopped and (stopped or out.count < before)) events |= p.POLLOUT;
        io_wait.notifyEvents(&term.input, events);
    }
    var events: u16 = if (out.count != before or out.control != control) out.events() else 0;
    if (!writable and pair.writable()) events |= p.POLLOUT;
    if (events != 0) io_wait.notifyEvents(out, events);
    return n;
}

fn transmit(endpoint: *Endpoint, bytes: []const u8) Error!usize {
    const pair = endpoint.pair;
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (endpoint.master) return feed(pair, bytes);
    const expand = try pair.term.writeModeLocked();
    if (pair.out.stopped) return 0;
    const n = pair.out.append(bytes, expand);
    if (n > 0) io_wait.notifyEvents(&pair.out, p.POLLIN);
    return n;
}

fn write(node: *Vnode, bytes: []const u8, nonblocking: bool) Error!usize {
    const endpoint = Endpoint.from(node);
    const pair = endpoint.pair;
    var total: usize = 0;
    while (total < bytes.len) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        if (endpoint.master) waiter.watch(&pair.out) else waiter.watch(&pair.term.input);
        defer waiter.cancel();
        // Bound interrupt latency when the master pastes many input lines.
        const n = transmit(endpoint, bytes[total..][0..@min(256, bytes.len - total)]) catch |err|
            return if (total > 0) total else err;
        if (n > 0) {
            total += n;
            continue;
        }
        if (total > 0) return total;
        if (nonblocking) return error.WouldBlock;
        try waiter.waitInterruptible(std.math.maxInt(u64));
    }
    return total;
}

/// A borrowed device view. The caller retains its file through the ioctl.
pub const Handle = struct {
    term: *Terminal,
    master: bool = false,

    fn pair(self: Handle) !*Pair {
        if (self.term.transport == null) return error.NotTerminal;
        return @fieldParentPtr("term", self.term);
    }

    fn controller(self: Handle) !*Pair {
        if (!self.master) return error.NotTerminal;
        return self.pair();
    }

    /// The index is immutable while this master remains pinned.
    pub fn number(self: Handle) !u32 {
        return (try self.controller()).index;
    }

    /// Retain the exact peer path without looking up its numeric index.
    pub fn peer(self: Handle) !*Vnode {
        const target = try self.controller();
        target.path.retain();
        return &target.path;
    }

    /// Locking affects future opens only.
    pub fn slaveLock(self: Handle, update: ?bool) !i32 {
        const target = try self.controller();
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (update) |value| target.locked = value;
        return @intFromBool(target.locked);
    }

    /// Enable control records in the master input stream.
    pub fn packet(self: Handle, update: ?bool) !i32 {
        const target = try self.controller();
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (update) |value| target.out.setPacket(value);
        return @intFromBool(target.out.packet);
    }

    /// Distinct opens of an exclusive slave fail until exclusivity is cleared.
    pub fn exclusive(self: Handle, update: ?bool) !i32 {
        if (self.master or self.term.transport == null) return error.NotTerminal;
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (update) |value| self.term.exclusive = value;
        return @intFromBool(self.term.exclusive);
    }

    /// Send an allowed terminal signal to this slave's foreground job.
    pub fn signal(self: Handle, sig: u32) !void {
        const target = try self.controller();
        if (sig != p.SIGINT and sig != p.SIGQUIT and sig != p.SIGTSTP) return error.InvalidArgument;
        const guard = lock().lock();
        defer lock().unlock(guard);
        const group = target.term.control.foreground_group;
        if (group != 0) proc.signal.groupLocked(group, sig);
    }

    /// Stop or resume output, or transmit a configured flow-control byte.
    pub fn flow(self: Handle, caller: *proc.Process, action: u64) !void {
        if (self.master) return error.NotTerminal;
        const target = try self.pair();
        const guard = lock().lock();
        defer lock().unlock(guard);
        try target.term.checkOutputLocked(caller);
        const out = &target.out;
        switch (action) {
            0, 1 => {
                out.stop(action == 0);
                io_wait.notifyEvents(&target.term.input, if (out.stopped) 0 else p.POLLOUT);
            },
            2, 3 => {
                const c = self.term.mode.cc[if (action == 2) tty.VSTOP else tty.VSTART];
                if (c != 0 and out.append(&.{c}, false) == 0) return error.WouldBlock;
            },
            else => return error.InvalidArgument,
        }
        io_wait.notifyEvents(out, out.events());
    }
};

/// Only open instances, never the path inode, carry a terminal endpoint.
pub fn handle(node: *Vnode) ?Handle {
    if (node.ops != &endpoint_ops) return null;
    const endpoint = Endpoint.from(node);
    return .{ .term = &endpoint.pair.term, .master = endpoint.master };
}

fn record(term: *const Terminal, slot: ?*const Pair) native.TerminalInfo {
    const out = term.transport;
    return .{
        .index = if (slot) |pair| @intCast(pair.index) else -1,
        .session = term.control.session,
        .foreground = term.control.foreground_group,
        .input_bytes = @intCast(term.input.available()),
        .output_bytes = if (out) |queue| @intCast(queue.count) else 0,
        .slave_opens = if (slot) |pair| @intCast(pair.slaves) else 0,
        .rows = term.window.rows,
        .cols = term.window.cols,
        .canonical = @intFromBool(term.mode.canonical()),
        .echo = @intFromBool(term.mode.lflag & tty.ECHO != 0),
        .locked = @intFromBool(if (slot) |pair| pair.locked else false),
        .exclusive = @intFromBool(term.exclusive),
        .packet = @intFromBool(if (out) |queue| queue.packet else false),
        .stopped = @intFromBool(if (out) |queue| queue.stopped else false),
        .hung_up = @intFromBool(if (out) |queue| queue.closed else false),
    };
}

/// Linux device number for a retained controlling terminal. The lifecycle
/// lock protects the session association and PTY indices.
pub fn deviceNumberLocked(control: *proc.groups.Control) u32 {
    const term = Terminal.fromControlLocked(control);
    if (term == @import("console.zig").device()) return (5 << 8) | 1;
    for (&slots) |*slot| if (&slot.term == term) return (136 << 8) | slot.index;
    return 0;
}

/// Observe the serial console, live pairs and slaves retained after hangup.
/// Taking a snapshot cannot open a device or affect a waiting reader.
pub fn snapshot(rows: []native.TerminalInfo) usize {
    if (rows.len == 0) return 0;
    const guard = lock().lock();
    defer lock().unlock(guard);
    rows[0] = record(@import("console.zig").device(), null);
    var count: usize = 1;
    for (&slots) |*slot| {
        if (count >= rows.len) break;
        if (!slot.published() and slot.slaves == 0) continue;
        rows[count] = record(&slot.term, slot);
        count += 1;
    }
    return count;
}
