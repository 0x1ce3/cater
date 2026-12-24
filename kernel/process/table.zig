//! Layer 3 process table, threads and retained process state. Membership,
//! signal accounting and terminal control use one rank-3 lifecycle lock.
//! Each running task owns its syscall scratch until the final switch.

const std = @import("std");
const mem = std.mem;
const hal = @import("../hal/hal.zig");
const ob = @import("../objects/object.zig");
const ob_handle = @import("../objects/handle.zig");
const Image = @import("image.zig").Image;
const spinlock = @import("../core/sync/spinlock.zig");
const wait_queue = @import("../core/sched/wait_queue.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const posix_abi = @import("cater_abi").posix;
const native = @import("cater_abi").native;
const vfs = @import("../fs/vfs/mod.zig");
const fd_table_mod = @import("fd_table.zig");
const signals = @import("signals.zig");
const Counters = @import("../core/sched/runtime.zig").Counters;
const timers = @import("timer_table.zig");
const resources = @import("limit_state.zig");

/// Per-process bound on runnable and blocked user threads.
pub const max_tasks: usize = native.thread_capacity;
/// Shared POSIX descriptor table.
pub const FdTable = fd_table_mod.FdTable;

/// Maximum simultaneously active + unreaped zombie processes.
pub const max_processes: usize = native.process_capacity;

/// Process execution lifecycle state.
pub const ProcessState = enum(u8) {
    running = 0,
    zombie = 1,
    detached = 2,
};

fn toLong(n: u64) i64 {
    return @intCast(@min(n, std.math.maxInt(i64)));
}

/// Disjoint execution totals and the highest resident set of any one image.
pub const Usage = struct {
    cpu: Counters = .{},
    peak_kib: u64 = 0,

    /// Child usage includes its own collected descendants. A peak is not
    /// additive, even for multiple children running at the same time.
    pub fn add(self: *Usage, other: Usage) void {
        self.cpu.add(other.cpu);
        self.peak_kib = @max(self.peak_kib, other.peak_kib);
    }

    /// Marshal only measured fields. All other counters default to zero.
    pub fn record(self: Usage) posix_abi.Rusage {
        return .{
            .ru_utime = .fromMicros(self.cpu.user_us),
            .ru_stime = .fromMicros(self.cpu.system_us),
            .ru_maxrss = toLong(self.peak_kib),
            .ru_minflt = toLong(self.cpu.minor_faults),
            .ru_majflt = toLong(self.cpu.major_faults),
            .ru_nvcsw = toLong(self.cpu.voluntary),
            .ru_nivcsw = toLong(self.cpu.involuntary),
        };
    }
};

/// Process-wide membership survives exec and the group leader's exit.
pub const Membership = struct {
    pgid: u32,
    sid: u32,

    /// A session leader is also the leader of its initial process group.
    pub fn initial(pid: u32) Membership {
        return .{ .pgid = pid, .sid = pid };
    }
};

/// Process-visible terminal association. A console or PTY embeds this
/// record for its entire lifetime. Both callbacks run under the lifecycle
/// lock and must neither sleep nor acquire that lock recursively.
pub const Control = struct {
    session: u32 = 0,
    foreground_group: u32 = 0,
    releaseLocked: *const fn (*Control) void,
    membershipChangedLocked: *const fn (*Control) void,

    /// Link the session leader before it can become runnable.
    pub fn attachLocked(self: *Control, leader: *Process) void {
        std.debug.assert(leader.controlling_tty == null and self.session == 0);
        self.session = leader.membership.sid;
        self.foreground_group = leader.membership.pgid;
        leader.controlling_tty = self;
    }

    /// Clear every borrowed association before a PTY slot may be reused.
    pub fn clearLocked(self: *Control) u32 {
        const fg = self.foreground_group;
        if (self.session != 0) {
            for (tableLocked()) |entry| {
                const target = entry orelse continue;
                if (target.controlling_tty == self) target.controlling_tty = null;
            }
        }
        self.session = 0;
        self.foreground_group = 0;
        return fg;
    }
};

/// One Linux TID and the resources that are private even under CLONE_VM.
pub const Task = struct {
    process: *Process,
    tid: u32,
    started_us: u64,
    thread: *scheduler.Thread,
    node: std.DoublyLinkedList.Node = .{},
    signals: signals.Local = .{},
    restart_arg: ?u64 = null,
    fault_signal: ?signals.Event = null,
    clear_child_tid: u64 = 0,
    robust_head: u64 = 0,
    exiting: bool = false,
    io_scratch: ?*[4096]u8 = null,

    /// Construct the user context without making it runnable.
    pub fn create(p: *Process, tid: u32, frame: hal.Trap.TrapFrame) !*Task {
        const task = try p.allocator.create(Task);
        errdefer p.allocator.destroy(task);
        const thread = try scheduler.createUserThread(p.name(), task, p.image.space.pt_root, frame);
        task.* = .{ .process = p, .tid = tid, .thread = thread, .started_us = @import("../core/time.zig").uptimeUs() };
        return task;
    }

    /// A failed clone never publishes the TCB or its kernel stack.
    pub fn discard(self: *Task) void {
        const alloc = self.process.allocator;
        self.thread.discardUnstarted(alloc);
        alloc.destroy(self);
    }

    /// The reaper owns this task once removed from the process list.
    pub fn destroyExited(self: *Task) void {
        const alloc = self.process.allocator;
        self.thread.destroyExited(alloc);
        if (self.io_scratch) |page| alloc.destroy(page);
        alloc.destroy(self);
    }

    /// Borrow scratch across a potentially blocking syscall.
    pub fn ioBuffer(self: *Task) error{OutOfMemory}!*[4096]u8 {
        if (self.io_scratch) |page| return page;
        const page = try self.process.allocator.create([4096]u8);
        self.io_scratch = page;
        return page;
    }

    /// Convert an active or retired list node while its owner is locked.
    pub fn fromNode(node: *std.DoublyLinkedList.Node) *Task {
        return @fieldParentPtr("node", node);
    }
};

/// First-class Cater `Process` kernel object (`ob.ObjectType.process`).
pub const Process = struct {
    /// Unified intrusive kernel object header.
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    pid: u32,
    ppid: u32,
    membership: Membership = undefined,
    started_us: u64 = 0,
    executed: bool = false,
    vfork_active: bool = false,
    adopted: bool = false,
    controlling_tty: ?*Control = null,
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,
    state: ProcessState = .running,
    /// Linux-encoded `wait4` exit/signal status (`(code & 0xFF) << 8` or `sig & 0x7F`).
    wait_status: i32 = 0,
    // Shared with signal producers under the process table lock.
    signals: signals.State = .{},
    timers: timers.Table = .{},
    limits: resources.Limits = .{},
    child_event: ?i32 = null,
    // The lifecycle lock covers live membership and group transitions.
    clone_mutex: @import("../core/sched/mutex.zig").Mutex = .{},
    tasks: std.DoublyLinkedList = .{},
    task_count: usize = 0,
    creating_task: bool = false,
    retired: usize = 0,
    // Fold a departing thread into the process exactly when it leaves
    // the list. Only a consuming final wait may update child_usage.
    retired_usage: Usage = .{},
    child_usage: Usage = .{},
    last_task: ?*Task = null,
    group_status: ?i32 = null,
    exec_owner: ?*Task = null,
    drained: wait_queue.WaitQueue = .{},
    creation_mask: std.atomic.Value(u32) = .init(0o022),
    image: *Image,
    fd_table: FdTable,
    handle_table: ob_handle.HandleTable,
    cwd_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    cwd: ?*vfs.Vnode = null,
    /// Child transitions, caught signals and resumption share this queue.
    child_exit_wq: wait_queue.WaitQueue = .{},

    /// Initialize the intrusive process header before publication.
    pub fn newHeader() ob.ObjectHeader {
        return ob.ObjectHeader.init(.process, &object_vtable);
    }

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyFromHeader,
    };

    /// Borrow the calling thread's scratch page across a synchronous syscall.
    pub fn ioBuffer(self: *Process) error{OutOfMemory}!*[4096]u8 {
        const task = currentTask();
        std.debug.assert(task.process == self);
        return task.ioBuffer();
    }

    /// A group exit stops every member. Exec keeps only its initiating task.
    pub fn leavingLocked(self: *const Process, task: *Task) bool {
        return self.group_status != null or (self.exec_owner != null and self.exec_owner != task);
    }

    /// Find a live member while holding the lifecycle lock.
    pub fn findTaskLocked(self: *Process, tid: u32) ?*Task {
        var node = self.tasks.first;
        while (node) |n| : (node = n.next) {
            const task = Task.fromNode(n);
            if (!task.exiting and task.tid == tid) return task;
        }
        return null;
    }

    /// Safely downcasts a generic `*ob.ObjectHeader` to `*Process`.
    pub fn fromHeader(hdr: *ob.ObjectHeader) ?*Process {
        return hdr.downcast(Process, .process);
    }

    /// Increments the atomic reference count on this `Process`.
    pub fn retain(self: *Process) void {
        self.header.retain();
    }

    /// Decrements the reference count and destroys the `Process` upon reaching zero.
    pub fn release(self: *Process) void {
        self.header.release();
    }

    /// Returns the process's short name slice.
    pub fn name(self: *const Process) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Pin the working directory for a walk. Null denotes the global root.
    pub fn retainCwd(self: *Process) ?*vfs.Vnode {
        const guard = self.cwd_lock.lock();
        defer self.cwd_lock.unlock(guard);
        if (self.cwd) |dir| dir.retain();
        return self.cwd;
    }

    /// Borrow a directory and replace the process reference atomically.
    pub fn setCwd(self: *Process, dir: ?*vfs.Vnode) void {
        if (dir) |node| node.retain();
        const guard = self.cwd_lock.lock();
        const old = self.cwd;
        self.cwd = dir;
        self.cwd_lock.unlock(guard);
        if (old) |node| node.release();
    }

    /// Set the basename before publication or under the lifecycle lock.
    pub fn setName(self: *Process, label: []const u8) void {
        const base = if (mem.lastIndexOfScalar(u8, label, '/')) |idx|
            label[idx + 1 ..]
        else
            label;
        const n = @min(base.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], base[0..n]);
        self.name_len = @intCast(n);
    }

    fn destroyFromHeader(hdr: *ob.ObjectHeader) void {
        const self: *Process = @fieldParentPtr("header", hdr);
        const alloc = self.allocator;
        if (self.cwd) |dir| dir.release();
        self.fd_table.closeAll();
        self.handle_table.deinit();
        std.debug.assert(self.retired == 0 and self.task_count == 0);
        if (self.last_task) |last| last.destroyExited();
        self.image.release();
        alloc.destroy(self);
    }
};

var proc_table_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle);
var proc_table: [max_processes]?*Process = @splat(null);

/// Mutate slots only while publishing or reaping under the lifecycle lock.
pub fn slotsLocked() *[max_processes]?*Process {
    return &proc_table;
}

/// Serialize signal publication, parent changes and child state transitions.
pub fn lifecycleLock() *spinlock.IrqSpinLock {
    return &proc_table_lock;
}

/// Iterate over membership while the caller holds the lifecycle lock.
pub fn tableLocked() []const ?*Process {
    return &proc_table;
}

/// Borrow a process only until the caller releases the lifecycle lock.
pub fn findLocked(pid: u32) ?*Process {
    for (&proc_table) |slot| {
        const p = slot orelse continue;
        if (p.pid == pid and p.state != .detached) return p;
    }
    return null;
}

/// Thread IDs share the PID allocator, so tkill can search the live groups.
pub fn findTaskLocked(tid: u32) ?*Task {
    for (&proc_table) |slot| {
        const p = slot orelse continue;
        if (p.findTaskLocked(tid)) |task| return task;
    }
    return null;
}

/// Returns the `*Process` owning the currently executing thread, or `null` for kernel threads.
pub fn current() ?*Process {
    if (scheduler.currentThread().user_context == null) return null;
    return currentTask().process;
}

/// Borrow the execution context while handling a U-mode operation.
pub fn currentTask() *Task {
    return @ptrCast(@alignCast(scheduler.currentThread().user_context.?));
}

/// A parent outside the group in the same session prevents orphaning.
/// Reparenting to the system reaper cannot restore job control.
pub fn orphanedLocked(pgid: u32) bool {
    for (tableLocked()) |entry| {
        const member = entry orelse continue;
        if (member.state != .running or member.membership.pgid != pgid or member.adopted) continue;
        const parent = findLocked(member.ppid) orelse continue;
        if (parent.state == .running and parent.membership.sid == member.membership.sid and
            parent.membership.pgid != pgid) return false;
    }
    return true;
}

/// Charge each timer reservation once, even while its signal is pending.
/// Keep reserved records charged until a signal reader actually commits.
pub fn checkPendingLocked(owner: *Process) error{WouldBlock}!void {
    const ceiling = owner.limits.pending.current();
    if (ceiling == posix_abi.RLIM_INFINITY) return;
    var count: usize = 0;
    for (tableLocked()) |entry| {
        const member = entry orelse continue;
        if (member.task_count == 0) continue;
        count += member.signals.queue.charged() + member.timers.reservedCount();
        if (count >= ceiling) return error.WouldBlock;
        var cursor = member.tasks.first;
        while (cursor) |node| : (cursor = node.next) {
            count += Task.fromNode(node).signals.queue.charged();
            if (count >= ceiling) return error.WouldBlock;
        }
    }
}
