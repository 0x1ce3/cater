//! Layer 3 Process Executive (`Process`), lifecycle management, and U-mode fault containment.
//!
//! Coordinates isolated U-mode processes embedding `ob.ObjectHeader`
//! (`ObjectType.process`), pairing per-process `mm.AddressSpace` (CoW),
//! POSIX `FdTable`, capability `HandleTable`, ELF64 `spawnFromVfs` / `execveFromVfs`,
//! CoW fork and shared-image vfork, zombie reaping (`wait4`), and hardware trap-level
//! U-mode fault containment so faulting user code never panics the kernel.

const std = @import("std");
const mem = std.mem;
const hal = @import("../hal/hal.zig");
const ob = @import("../objects/object.zig");
const ob_handle = @import("../objects/handle.zig");
const mm_as = @import("../memory/address_space.zig");
const Image = @import("image.zig").Image;
const mm_slab = @import("../memory/slab.zig");
const usercopy = @import("../memory/usercopy.zig");
const mm_addr = @import("../memory/addr.zig");
const log = @import("../core/diagnostics/log.zig");
const spinlock = @import("../core/sync/spinlock.zig");
const wait_queue = @import("../core/sync/wait_queue.zig");
const scheduler = @import("../core/sched/scheduler.zig");
const posix_abi = @import("cater_abi").posix;
const native = @import("cater_abi").native;
const Control = groups.Control;
const vfs = @import("../fs/vfs/mod.zig");
const fd_table_mod = @import("fd_table.zig");
const elf_loader = @import("elf_loader.zig");
const signals = @import("signals.zig");
const futex = @import("futex.zig");
/// Signal delivery shares the process lifecycle lock with fork and wait.
pub const signal = @import("signal_delivery.zig");

/// Linux execution context owned by a single kernel thread.
pub const Task = @import("task.zig").Task;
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

/// Linux process group and session membership.
pub const groups = @import("groups.zig");
/// CPU clocks, memory peaks and collected child resource usage.
pub const accounting = @import("usage.zig");
/// Resource limit exchange and inheritance.
pub const resources = @import("limits.zig");
/// Per-thread policy, CPU weights and priority selection.
pub const scheduling = @import("scheduling.zig");
/// Process interval timers and POSIX timer notifications.
pub const timers = @import("timers.zig");
/// Shared selection and status conversion for wait4 and waitid.
pub const children = @import("child_wait.zig");

/// Process lifecycle, memory and executable loading failures.
pub const ProcError = error{
    BadUserPointer,
    ProcessTableFull,
    NoChild,
    InvalidSize,
    OutOfMemory,
} || vfs.VfsError || elf_loader.ElfLoadError || mm_as.AddressSpaceError || ob_handle.HandleError;

/// First-class Cater `Process` kernel object (`ob.ObjectType.process`).
pub const Process = struct {
    /// Unified intrusive kernel object header.
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    pid: u32,
    ppid: u32,
    membership: groups.Membership = undefined,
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
    clone_mutex: @import("../core/sync/mutex.zig").Mutex = .{},
    tasks: std.DoublyLinkedList = .{},
    task_count: usize = 0,
    creating_task: bool = false,
    retired: usize = 0,
    // Fold a departing thread into the process exactly when it leaves
    // the list. Only a consuming final wait may update child_usage.
    retired_usage: accounting.Usage = .{},
    child_usage: accounting.Usage = .{},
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

    fn setName(self: *Process, label: []const u8) void {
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
var next_pid: std.atomic.Value(u32) = .init(1);
// Only the lifecycle lock publishes IDs. Failed launches leave no trace.
var last_published_tid: u32 = 0;
var retired_tasks: std.DoublyLinkedList = .{};
var reaper_wait: wait_queue.WaitQueue = .{};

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

/// Capture one process list under the membership lock. The caller owns
/// the destination in kernel memory and copies to userspace after release.
pub fn snapshot(records: []native.ProcessInfo) error{}!usize {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    var n: usize = 0;
    for (&proc_table) |entry| {
        const p = entry orelse continue;
        if (n == records.len) break;
        if (p.state == .detached) continue;
        records[n] = .{
            .pid = p.pid,
            .ppid = p.ppid,
            .pgid = p.membership.pgid,
            .sid = p.membership.sid,
            .threads = @intCast(p.task_count),
            .state = if (p.state == .zombie) .zombie else if (p.signals.stopped) .stopped else .running,
            .name_len = p.name_len,
        };
        @memcpy(records[n].name[0..p.name_len], p.name());
        n += 1;
    }
    return n;
}

/// Read one live group while membership is stable. Each scheduler sample
/// takes only its owner's run queue lock and contains no kernel addresses.
pub fn threads(caller: *Process, pid: u32, records: []native.ThreadInfo) error{NoProcess}!usize {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    const target = if (pid == 0) caller else findLocked(pid) orelse return error.NoProcess;
    var n: usize = 0;
    var cursor = target.tasks.first;
    while (cursor) |node| : (cursor = node.next) {
        if (n == records.len) break;
        const task = Task.fromNode(node);
        const sample = scheduler.placement(task.thread);
        records[n] = .{
            .pid = target.pid,
            .tid = task.tid,
            .cpu = sample.cpu,
            .state = if (task.exiting) .exiting else switch (sample.state) {
                .ready => .ready,
                .running => .running,
                .sleeping => .sleeping,
                .blocked => .blocked,
                .waiting_io => .waiting_io,
                .exited => .exiting,
            },
            .policy = @intCast(scheduling.number(sample.settings.class)),
            .nice = sample.settings.nice,
            .reset_on_fork = @intFromBool(sample.settings.reset_on_fork),
            .allowed = sample.allowed,
            .migrations = sample.migrations,
            .user_us = sample.counters.user_us,
            .system_us = sample.counters.system_us,
            .voluntary = sample.counters.voluntary,
            .involuntary = sample.counters.involuntary,
        };
        n += 1;
    }
    return n;
}

/// Read the parent identity consistently with orphan adoption.
pub fn parentId(proc: *const Process) u32 {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    return proc.ppid;
}

/// Collect retired threads and children marked for automatic reaping. All final
/// references are dropped outside the lock, after leaving the exiting stack.
pub fn reapDetached(_: usize) void {
    while (true) {
        const guard = proc_table_lock.lock();
        if (retired_tasks.popFirst()) |node| {
            const task = Task.fromNode(node);
            const owner = task.process;
            proc_table_lock.unlock(guard);
            task.destroyExited();
            // The last member cannot destroy or replace the page table until
            // every previously retired member has switched to another root.
            const done = proc_table_lock.lock();
            owner.retired -= 1;
            _ = owner.drained.wakeAll();
            proc_table_lock.unlock(done);
            continue;
        }
        for (&proc_table) |*slot| {
            const child = slot.* orelse continue;
            if (child.state != .detached) continue;
            slot.* = null;
            proc_table_lock.unlock(guard);
            child.release();
            break;
        } else reaper_wait.sleepLocked(&proc_table_lock, guard);
    }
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

/// Returns the number of live (running + zombie) processes in the global table.
pub fn activeCount() u32 {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    var count: u32 = 0;
    for (&proc_table) |slot| {
        if (slot != null) count += 1;
    }
    return count;
}

/// Count visible process directories and report the last published TID.
pub fn population() struct { count: u32, last_tid: u32 } {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    var count: u32 = 0;
    for (&proc_table) |slot| {
        const owner = slot orelse continue;
        if (owner.state != .detached) count += 1;
    }
    return .{ .count = count, .last_tid = last_published_tid };
}

/// Resets the PID counter back to 1 when no processes are registered (used before launching PID 1).
pub fn resetPidCounterIfEmpty() void {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    for (&proc_table) |slot| {
        if (slot != null) return;
    }
    last_published_tid = 0;
    next_pid.store(1, .release);
}

/// Only the bootstrap caller supplies a console. Ordinary spawns
/// inherit the session and open descriptions of their parent.
pub const Origin = union(enum) {
    initial: *Control,
    parent: *Process,
};

/// Spawns a new U-mode process directly from an ELF64 executable stored in VFS.
pub fn spawnFromVfs(
    origin: Origin,
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
) ProcError!u32 {
    const gpa = mm_slab.allocator();
    const parent = if (origin == .parent) origin.parent else null;
    const base_cwd = if (parent) |p| p.retainCwd() else null;
    defer if (base_cwd) |dir| dir.release();

    const executable = try vfs.openExecutable(base_cwd, path);
    defer executable.release();
    const elf_bytes = try vfs.readContentsAlloc(gpa, executable);
    defer gpa.free(elf_bytes);

    const image = try Image.create(gpa);
    errdefer image.discard();
    const as = image.space;

    const effective_argv: []const []const u8 = if (argv.len > 0) argv else &.{path};
    try image.setProgram(executable.vnode, effective_argv);
    const loaded = try elf_loader.loadIntoAddressSpace(as, elf_bytes, path, effective_argv, envp, if (parent) |p| p.limits.memory() else .{});

    const proc = try gpa.create(Process);
    errdefer gpa.destroy(proc);

    var htab = ob_handle.HandleTable.init(gpa);
    htab.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);

    proc.* = .{
        .header = ob.ObjectHeader.init(.process, &Process.object_vtable),
        .allocator = gpa,
        .pid = next_pid.fetchAdd(1, .monotonic),
        .ppid = if (parent) |p| p.pid else 0,
        .creation_mask = .init(if (parent) |p| p.creation_mask.load(.monotonic) else 0o022),
        .image = image,
        .fd_table = FdTable.init(),
        .handle_table = htab,
    };
    proc.setName(path);
    proc.setCwd(base_cwd);
    errdefer proc.setCwd(null);
    errdefer proc.fd_table.closeAll();

    // Inherit parent's stdio (0/1/2) if spawned by another process, or bind `/dev/console`.
    if (parent) |p| {
        for (0..3) |fd_i| {
            const fd: u32 = @intCast(fd_i);
            if (p.fd_table.getRetained(fd)) |f| {
                defer f.release();
                _ = proc.fd_table.installAt(fd, f, false) catch {};
            } else |_| {}
        }
    } else {
        const con = try vfs.open(null, "/dev/console", posix_abi.O_RDWR, 0);
        defer con.release();
        _ = proc.fd_table.installAt(0, con, false) catch {};
        _ = proc.fd_table.installAt(1, con, false) catch {};
        _ = proc.fd_table.installAt(2, con, false) catch {};
    }

    const initial_frame = hal.Trap.initUserFrame(loaded.entry_pc, loaded.user_sp, 0);
    const pid = proc.pid;
    try start(proc, initial_frame, if (parent != null) .spawn else .{ .initial = origin.initial });
    return pid;
}

fn publishLocked(proc: *Process, task: *Task) void {
    last_published_tid = @max(last_published_tid, task.tid);
    proc.tasks.append(&task.node);
    proc.task_count += 1;
    signal.refreshLocked(proc);
}

/// Per-process clone resources checked by the Linux personality.
/// TID pointers belong to different address spaces after a normal fork.
pub const ForkOptions = struct {
    borrow: bool = false,
    stack: u64 = 0,
    tls: ?u64 = null,
    parent_tid: ?u64 = null,
    child_tid: ?u64 = null,
    clear_tid: u64 = 0,
    clear_handlers: bool = false,
};

const Start = union(enum) {
    fresh,
    initial: *Control,
    spawn,
    fork: ForkOptions,
};

fn start(proc: *Process, frame: hal.Trap.TrapFrame, kind: Start) ProcError!void {
    const task = try Task.create(proc, proc.pid, frame);
    proc.started_us = task.started_us;
    errdefer task.discard();
    {
        // Resolve CoW before taking the lifecycle lock and publish the
        // parent word only after all admission checks have passed.
        const options = if (kind == .fork) kind.fork else ForkOptions{};
        task.clear_child_tid = options.clear_tid;
        if (options.child_tid) |addr| try usercopy.AtomicWord.store(proc.image.space, addr, proc.pid);
        const parent_word = if (options.parent_tid) |addr|
            try usercopy.AtomicWord.lock(currentTask().process.image.space, addr, true)
        else
            null;
        defer if (parent_word) |word| word.unlock();
        const guard = proc_table_lock.lock();
        defer proc_table_lock.unlock(guard);
        // Publish the initial task, inherited signal state and membership
        // in one transaction. Group sends must never see a partial process.
        for (&proc_table) |*slot| {
            if (slot.* != null) continue;
            if (kind == .fresh or kind == .initial) {
                proc.membership = .initial(proc.pid);
                if (kind == .initial) kind.initial.attachLocked(proc);
            } else {
                const source = currentTask();
                std.debug.assert(source.process.pid == proc.ppid);
                proc.membership = source.process.membership;
                proc.controlling_tty = source.process.controlling_tty;
                try resources.checkTaskLocked(source.process);
                resources.inheritLocked(proc, source.process);
                proc.signals.inherit(&source.process.signals);
                task.signals.inherit(&source.signals, kind == .fork);
                if (kind == .spawn or options.clear_handlers) proc.signals.exec();
            }
            if (parent_word) |word| @atomicStore(u32, word.ptr, proc.pid, .release);
            proc.executed = kind != .fork;
            slot.* = proc;
            publishLocked(proc, task);
            break;
        } else return error.ProcessTableFull;
    }
    scheduler.enqueueReady(task.thread);
}

fn validateStack(proc: *Process, stack: u64) !void {
    if (stack <= mm_as.user_va_min or stack > mm_as.user_va_max or stack & (posix_abi.Clone.stack_alignment - 1) != 0)
        return error.InvalidArgument;
    const page = proc.image.space.lockUserPage(stack - 1, true) orelse return error.BadUserPointer;
    page.unlock();
}

/// Linux clone with shared memory, descriptors, cwd and dispositions. The
/// destination stack and both TID stores are checked before publication.
pub fn cloneThread(proc: *Process, frame: *const hal.Trap.TrapFrame, args: [6]u64) !u32 {
    const Clone = posix_abi.Clone;
    const flags = args[0];
    const stack = args[1];
    const tls = if (flags & Clone.settls != 0) args[3] else null;
    if (!Clone.isThread(flags)) return error.InvalidArgument;
    if (tls) |value| if (value >= mm_as.user_va_max) return error.InvalidArgument;
    try validateStack(proc, stack);
    // Serialize creators so the capacity check and user stores are one
    // transaction. A racing exec waits for this caller to leave the group.
    proc.clone_mutex.lock();
    defer proc.clone_mutex.unlock();
    {
        const guard = proc_table_lock.lock();
        defer proc_table_lock.unlock(guard);
        if (proc.task_count >= max_tasks or proc.group_status != null or proc.exec_owner != null) return error.WouldBlock;
        try resources.checkTaskLocked(proc);
        proc.creating_task = true;
    }
    errdefer {
        const guard = proc_table_lock.lock();
        proc.creating_task = false;
        proc_table_lock.unlock(guard);
    }
    const tid = next_pid.fetchAdd(1, .monotonic);
    const task = try Task.create(proc, tid, hal.Trap.cloneFrame(frame, stack, tls));
    errdefer task.discard();
    if (flags & Clone.child_cleartid != 0) task.clear_child_tid = args[4];
    if (flags & Clone.parent_settid != 0 and flags & Clone.child_settid != 0) {
        const word = try usercopy.AtomicWord.lock(proc.image.space, args[2], true);
        word.unlock();
    }
    if (flags & Clone.child_settid != 0) try usercopy.AtomicWord.store(proc.image.space, args[4], tid);
    if (flags & Clone.parent_settid != 0) try usercopy.AtomicWord.store(proc.image.space, args[2], tid);
    proc.image.space.shareRoot();
    const guard = proc_table_lock.lock();
    proc.creating_task = false;
    task.signals.inherit(&currentTask().signals, false);
    publishLocked(proc, task);
    proc_table_lock.unlock(guard);
    scheduler.enqueueReady(task.thread);
    return tid;
}

/// Spawns a minimal synthetic U-mode process executing raw machine code (for kernel self-tests).
pub fn spawnRawUmodeTest(name_label: []const u8, code_bytes: []const u8) ProcError!*Process {
    const gpa = mm_slab.allocator();
    const image = try Image.create(gpa);
    errdefer image.discard();
    const as = image.space;

    const code_va: u64 = 0x0000_0000_0040_0000;
    const stack_va: u64 = 0x0000_0000_0050_0000;
    try as.mapSegmentZeroed(code_va, mm_addr.page_size, .{ .read = true, .write = false, .execute = true }, false, .{});
    try as.writeInitialImageBytes(code_va, code_bytes);
    try as.mapSegmentZeroed(stack_va, mm_addr.page_size, .{ .read = true, .write = true, .execute = false }, true, .{});
    hal.Cpu.syncInstructionCache();

    const proc = try gpa.create(Process);
    errdefer gpa.destroy(proc);

    var htab = ob_handle.HandleTable.init(gpa);
    htab.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);

    proc.* = .{
        .header = ob.ObjectHeader.init(.process, &Process.object_vtable),
        .allocator = gpa,
        .pid = next_pid.fetchAdd(1, .monotonic),
        .ppid = 0,
        .image = image,
        .fd_table = FdTable.init(),
        .handle_table = htab,
    };
    proc.setName(name_label);
    errdefer proc.fd_table.closeAll();

    if (vfs.isReady()) {
        if (vfs.open(null, "/dev/console", posix_abi.O_RDWR, 0)) |con| {
            defer con.release();
            _ = proc.fd_table.installAt(0, con, false) catch {};
            _ = proc.fd_table.installAt(1, con, false) catch {};
            _ = proc.fd_table.installAt(2, con, false) catch {};
        } else |_| {}
    }

    const frame = hal.Trap.initUserFrame(code_va, stack_va + mm_addr.page_size - 16, 0);
    try start(proc, frame, .fresh);
    return proc;
}

/// Fork creates an independent CoW image. Linux vfork borrows the image
/// until exec or exit, while all other process resources remain separate.
pub fn cloneProcess(parent: *Process, parent_frame: *const hal.Trap.TrapFrame, options: ForkOptions) !u32 {
    const stack = options.stack;
    if (stack != 0) try validateStack(parent, stack);
    if (options.tls) |tls| if (tls >= mm_as.user_va_max) return error.InvalidArgument;
    const gpa = mm_slab.allocator();
    const image = if (options.borrow) parent.image.share() else try parent.image.fork();
    errdefer image.discard();

    const child = try gpa.create(Process);
    errdefer gpa.destroy(child);

    var child_htab = ob_handle.HandleTable.init(gpa);
    child_htab.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);
    errdefer child_htab.deinit();
    try child_htab.cloneFrom(&parent.handle_table);

    child.* = .{
        .header = ob.ObjectHeader.init(.process, &Process.object_vtable),
        .allocator = gpa,
        .pid = next_pid.fetchAdd(1, .monotonic),
        .ppid = parent.pid,
        .vfork_active = options.borrow,
        .creation_mask = .init(parent.creation_mask.load(.monotonic)),
        .image = image,
        .fd_table = FdTable.init(),
        .handle_table = child_htab,
    };
    child.setName(parent.name());
    child.cwd = parent.retainCwd();
    errdefer child.setCwd(null);
    child.fd_table.cloneFrom(&parent.fd_table);
    errdefer child.fd_table.closeAll();

    const child_frame = hal.Trap.cloneFrame(parent_frame, if (stack == 0) null else stack, options.tls);
    const child_pid = child.pid;
    try start(child, child_frame, .{ .fork = options });
    // Publication can immediately race automatic or sibling reaping. The
    // PID remains sufficient even if the child has already disappeared.
    if (options.borrow) waitVfork(parent, child_pid);
    return child_pid;
}

fn waitVfork(parent: *Process, child_pid: u32) void {
    const task = currentTask();
    const kill = posix_abi.signalBit(posix_abi.SIGKILL);
    while (true) {
        const guard = proc_table_lock.lock();
        const child = findLocked(child_pid);
        if (child == null or !child.?.vfork_active or parent.leavingLocked(task)) {
            proc_table_lock.unlock(guard);
            return;
        }
        // A normal signal must not run a handler on the borrowed stack.
        // Fatal group teardown is safe because the child owns its image.
        if ((task.signals.queue.available() | task.signals.selected) & kill != 0) {
            proc_table_lock.unlock(guard);
            exitCurrentSignal(posix_abi.SIGKILL);
        }
        parent.child_exit_wq.sleepLocked(&proc_table_lock, guard);
    }
}

fn completeVforkLocked(child: *Process) void {
    if (!child.vfork_active) return;
    child.vfork_active = false;
    if (findLocked(child.ppid)) |parent| _ = parent.child_exit_wq.wakeAll();
}

/// Replaces `proc`'s memory image in-place with the ELF64 binary at `path` (`execve`).
///
/// Loads the new `AddressSpace` completely before tearing down the old one so failures
/// leave the calling process intact to receive `-ENOENT`/`-ENOEXEC`.
pub fn execveFromVfs(
    proc: *Process,
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    frame: *hal.Trap.TrapFrame,
) ProcError!void {
    const gpa = mm_slab.allocator();
    const cwd = proc.retainCwd();
    defer if (cwd) |dir| dir.release();

    const executable = try vfs.openExecutable(cwd, path);
    defer executable.release();
    const elf_bytes = try vfs.readContentsAlloc(gpa, executable);
    defer gpa.free(elf_bytes);

    const replacement = try Image.create(gpa);
    errdefer replacement.discard();
    const new_as = replacement.space;

    const effective_argv: []const []const u8 = if (argv.len > 0) argv else &.{path};
    try replacement.setProgram(executable.vnode, effective_argv);
    const loaded = try elf_loader.loadIntoAddressSpace(new_as, elf_bytes, path, effective_argv, envp, proc.limits.memory());

    // Report image and writeback failures before stopping sibling threads.
    {
        proc.image.space.mapping_mutex.lock();
        defer proc.image.space.mapping_mutex.unlock();
        try proc.image.files.sync(0, mm_as.user_va_max);
    }
    const task = currentTask();
    {
        const guard = proc_table_lock.lock();
        defer proc_table_lock.unlock(guard);
        if (proc.group_status != null or proc.exec_owner != null) return error.WouldBlock;
        // The exec can no longer fail. Serialize this point against the
        // parent's last opportunity to assign the child to a job.
        proc.executed = true;
        proc.exec_owner = task;
        signal.refreshLocked(proc);
    }
    waitForSiblings(proc, 1);
    // No other task can return to the old image or install a new mapping.
    // Finish any writes made while the other threads were stopping.
    const previous = proc.image;
    const old_as = previous.space;
    futex.releaseRobust(old_as, task.tid, task.robust_head);
    previous.leave();
    task.clear_child_tid = 0;
    task.signals.stack = .{};
    task.signals.restore_mask = null;
    {
        const guard = proc_table_lock.lock();
        proc.retired_usage.peak_kib = @max(proc.retired_usage.peak_kib, old_as.peakResidentKiB());
        timers.execLocked(proc);
        proc.image = replacement;
        completeVforkLocked(proc);
        task.tid = proc.pid;
        task.robust_head = 0;
        proc.exec_owner = null;
        proc.setName(path);
        proc.signals.exec();
        signal.refreshLocked(proc);
        proc_table_lock.unlock(guard);
    }
    const cur_thread = scheduler.currentThread();
    cur_thread.user_pt_root = new_as.pt_root;
    new_as.pt_root.activate();

    proc.fd_table.closeOnExec();
    frame.* = hal.Trap.initUserFrame(loaded.entry_pc, loaded.user_sp, 0);

    previous.release();
}

fn waitForSiblings(proc: *Process, survivors: usize) void {
    while (true) {
        const guard = proc_table_lock.lock();
        if (proc.task_count == survivors and proc.retired == 0) {
            proc_table_lock.unlock(guard);
            return;
        }
        proc.drained.sleepLocked(&proc_table_lock, guard);
    }
}

/// Exit just the calling thread. The last member publishes a process status.
pub fn exitThread(exit_code: i32) noreturn {
    terminateCurrent((exit_code & 0xff) << 8, false);
}

/// Linux exit_group records one status and interrupts all sibling waits.
pub fn exitCurrent(exit_code: i32) noreturn {
    terminateCurrent((exit_code & 0xff) << 8, true);
}

/// An unhandled synchronous or fatal signal terminates the entire group.
pub fn exitCurrentSignal(sig: i32) noreturn {
    terminateCurrent(sig & 0x7f, true);
}

fn terminateCurrent(status: i32, group: bool) noreturn {
    const task = currentTask();
    const proc = task.process;
    // A fatal trap can enter with IRQs masked. No returning user context
    // remains, so clear-child-TID and file writeback may fault or sleep.
    hal.Cpu.enableIrq();
    {
        const guard = proc_table_lock.lock();
        // Stop routing new signals before a joiner observes the TID clear.
        task.exiting = true;
        timers.threadExitLocked(proc, task.tid);
        if (group and proc.group_status == null) proc.group_status = status;
        signal.refreshLocked(proc);
        proc_table_lock.unlock(guard);
    }
    futex.releaseRobust(proc.image.space, task.tid, task.robust_head);
    if (task.clear_child_tid != 0) futex.clearTid(proc.image.space, task.clear_child_tid);

    const wstatus = blk: {
        const guard = proc_table_lock.lock();
        proc.tasks.remove(&task.node);
        proc.task_count -= 1;
        if (proc.task_count != 0) {
            proc.retired_usage.cpu.add(scheduler.usage(task.thread));
            proc.retired += 1;
            task.node = .{};
            retired_tasks.append(&task.node);
            _ = reaper_wait.wakeOne();
            signal.refreshLocked(proc);
            // The reaper waits for the release store in the final switch.
            // Do not let a preemption temporarily clear on_cpu before exit.
            proc_table_lock.unlockKeepIrqDisabled(guard);
            scheduler.exitCurrentThread();
        }
        timers.exitLocked(proc);
        proc.last_task = task;
        const final = proc.group_status orelse status;
        proc_table_lock.unlock(guard);
        break :blk final;
    };
    waitForSiblings(proc, 0);
    proc.image.leave();

    // Release all user resources before transitioning to zombie.
    proc.setCwd(null);
    proc.fd_table.closeAll();
    proc.handle_table.deinit();

    {
        const guard = proc_table_lock.lock();
        const stopped = groups.StoppedGroups.captureLocked();
        proc.wait_status = wstatus;
        proc.retired_usage = accounting.ownLocked(proc);
        proc.state = .zombie;
        completeVforkLocked(proc);
        if (proc.controlling_tty) |term| {
            if (term.session == proc.pid) term.releaseLocked(term);
            proc.controlling_tty = null;
        }

        // Reparent any living/zombie children to PID 1 (init) and wake init if any are zombies.
        var init_proc: ?*Process = null;
        var reparented_zombie = false;
        for (&proc_table) |maybe_p| {
            const p = maybe_p orelse continue;
            if (p.pid == 1 and p != proc) init_proc = p;
        }
        for (&proc_table) |maybe_p| {
            const p = maybe_p orelse continue;
            if (p.ppid == proc.pid) {
                p.ppid = 1;
                p.adopted = true;
                if (p.state == .zombie) reparented_zombie = true;
            }
        }
        if (reparented_zombie) {
            if (init_proc) |init_p| {
                _ = init_p.child_exit_wq.wakeAll();
            }
        }

        stopped.resumeOrphansLocked();
        if (findLocked(proc.ppid)) |parent| {
            if (parent.signals.autoReap()) {
                proc.state = .detached;
                _ = reaper_wait.wakeOne();
            }
            const record = (children.Result{ .pid = proc.pid, .wstatus = wstatus }).info();
            signal.childChangedLocked(parent, proc, record.code, @intCast(record.value));
        }
        // A parent can now remove the zombie and wait for on_cpu to clear.
        // A preemption here would also clear on_cpu, even though this thread
        // was still runnable and would later resume on the reclaimed stack.
        proc_table_lock.unlockKeepIrqDisabled(guard);
    }

    scheduler.exitCurrentThread();
}

/// Select and optionally consume one child transition under the lifecycle
/// lock. The winning waiter releases a zombie after dropping the lock.
pub fn waitChild(parent: *Process, request: children.Request) ProcError!children.Result {
    var guard = proc_table_lock.lock();
    const selector = request.selector.resolve(parent.membership.pgid);
    while (true) {
        var eligible = false;
        for (&proc_table) |*slot| {
            const child = slot.* orelse continue;
            if (child.ppid != parent.pid or child.state == .detached) continue;
            if (!selector.matches(child.pid, child.membership.pgid)) continue;
            const exited = child.state == .zombie;
            if (exited and request.options & posix_abi.WEXITED == 0) continue;
            eligible = true;
            const status = if (exited) child.wait_status else child.child_event orelse continue;
            if (!request.accepts(status)) continue;

            const result = children.Result{
                .pid = child.pid,
                .wstatus = status,
                .usage = accounting.treeLocked(child),
            };
            const consume = request.options & posix_abi.WNOWAIT == 0;
            if (consume) {
                if (exited) {
                    parent.child_usage.add(result.usage);
                    slot.* = null;
                    // Other threads waiting for this child may now have none.
                    _ = parent.child_exit_wq.wakeAll();
                } else child.child_event = null;
            }
            proc_table_lock.unlock(guard);
            if (consume and exited) child.release();
            return result;
        }
        if (!eligible) {
            proc_table_lock.unlock(guard);
            return error.NoChild;
        }
        if (request.options & posix_abi.WNOHANG != 0) {
            proc_table_lock.unlock(guard);
            return .{};
        }
        if (scheduler.currentThread().io_interrupted.load(.acquire)) {
            proc_table_lock.unlock(guard);
            return error.Interrupted;
        }
        parent.child_exit_wq.sleepLocked(&proc_table_lock, guard);
        guard = proc_table_lock.lock();
    }
}

/// Waits for and reaps a kernel-spawned U-mode test child (`ppid == 0`), returning its `wstatus`.
pub fn waitAndReapKernelChild(child: *Process) i32 {
    while (true) {
        const guard = proc_table_lock.lock();
        if (child.state == .zombie) {
            const wstatus = child.wait_status;
            for (&proc_table) |*slot| {
                if (slot.* == child) {
                    slot.* = null;
                    break;
                }
            }
            proc_table_lock.unlock(guard);
            child.release();
            return wstatus;
        }
        proc_table_lock.unlock(guard);
        scheduler.sleepMs(2);
    }
}

/// Upward HAL trap exception hook handling CoW/demand page faults and U-mode fault containment.
///
/// Guarantees that unhandled U-mode exceptions terminate only the faulting user process
/// without ever panicking the kernel.
pub fn handleTrapException(info: hal.trap_types.TrapInfo, _: *anyopaque) bool {
    const proc = current() orelse return false;

    var bus = false;
    if (info.from_user and (info.kind == .page_fault_read or info.kind == .page_fault_write or info.kind == .page_fault_exec)) {
        // A file fault can block for the volume mutex and disk I/O, exactly
        // like a syscall. Trap return requires interrupts masked again.
        hal.Cpu.enableIrq();
        defer hal.Cpu.disableIrq();
        if (proc.image.space.resolveUserFault(info.fault_addr, info.kind == .page_fault_write, info.kind == .page_fault_exec)) |from_storage| {
            scheduler.recordFault(from_storage);
            return true;
        } else |err| bus = err == error.BusError;
    }

    if (info.from_user) {
        const sig: i32 = switch (info.kind) {
            .illegal_instruction => posix_abi.SIGILL,
            .breakpoint => posix_abi.SIGTRAP,
            .page_fault_read, .page_fault_write, .page_fault_exec => if (bus) posix_abi.SIGBUS else posix_abi.SIGSEGV,
            else => posix_abi.SIGBUS,
        };
        if (signal.queueFault(proc, @intCast(sig), info)) return true;
        log.warn(
            .proc,
            "U-mode fault containment: terminating pid={d} ({s}) sig={d} kind={s} pc=0x{x:0>16} address=0x{x:0>16}",
            .{ proc.pid, proc.name(), sig, @tagName(info.kind), info.instruction_ptr, info.fault_addr },
        );
        exitCurrentSignal(sig);
    }

    return false;
}
