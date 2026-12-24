//! Layer 3 process observation. Only numeric identities escape task
//! enumeration. Pin processes, files or images across independent locks.
//! Never format text, take the VM lock or drop a last reference under the
//! process lifecycle lock.

const std = @import("std");
const proc = @import("process.zig");
const fd_table = @import("fd_table.zig");
const Image = @import("image.zig").Image;
const scheduler = @import("../core/sched/scheduler.zig");
const v = @import("../fs/vfs/vnode.zig");
const p = @import("cater_abi").posix;
const lock = proc.lifecycleLock;
const Error = v.VfsError;

/// A zero thread ID selects the whole process.
pub const Subject = struct { pid: u32, tid: u32 = 0 };
/// A retained descriptor with flags sampled in the same transaction.
pub const Descriptor = fd_table.Descriptor;
/// Upper bound for one process's numbered file entries.
pub const max_fds = fd_table.max_fds;
/// The observer never dereferences a terminal implementation.
pub const TerminalNumber = fn (*proc.groups.Control) u32;

fn ownerLocked(key: Subject) Error!*proc.Process {
    const owner = proc.findLocked(key.pid) orelse return error.NotFound;
    if (key.tid != 0 and owner.findTaskLocked(key.tid) == null) return error.NotFound;
    return owner;
}

fn retainOwner(key: Subject) Error!*proc.Process {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const owner = try ownerLocked(key);
    owner.retain();
    return owner;
}

/// Reject stale parents even when looking up a fixed child name.
pub fn check(key: Subject) Error!void {
    if (key.pid == 0) return;
    const guard = lock().lock();
    defer lock().unlock(guard);
    _ = try ownerLocked(key);
}

/// Distinguish the caller from its leader without retaining either.
pub fn current(thread: bool) Error!Subject {
    const owner = proc.current() orelse return error.NotFound;
    return .{ .pid = owner.pid, .tid = if (thread) proc.currentTask().tid else 0 };
}

/// Resolve a PID or a TID in the shared numeric namespace.
pub fn numeric(id: u32) Error!Subject {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (proc.findLocked(id) != null) return .{ .pid = id };
    const task = proc.findTaskLocked(id) orelse return error.NotFound;
    return .{ .pid = task.process.pid, .tid = id };
}

/// A per-open bound for all dynamic directories.
pub const capacity = @max(proc.max_processes, proc.max_tasks, fd_table.max_fds);

/// Snapshot published numbers. Subsequent child walks revalidate the IDs.
pub fn members(key: Subject, kind: enum { processes, threads, descriptors }, numbers: *[capacity]u32) Error!usize {
    var count: usize = 0;
    switch (kind) {
        .processes => {
            const guard = lock().lock();
            defer lock().unlock(guard);
            for (proc.tableLocked()) |entry| {
                const owner = entry orelse continue;
                if (owner.state == .detached) continue;
                numbers[count] = owner.pid;
                count += 1;
            }
        },
        .threads => {
            const guard = lock().lock();
            defer lock().unlock(guard);
            const owner = try ownerLocked(key);
            var cursor = owner.tasks.first;
            while (cursor) |node| : (cursor = node.next) {
                const task = proc.Task.fromNode(node);
                if (task.exiting) continue;
                numbers[count] = task.tid;
                count += 1;
            }
        },
        .descriptors => {
            const owner = try retainOwner(key);
            defer owner.release();
            return owner.fd_table.listNumbers(numbers[0..fd_table.max_fds]);
        },
    }
    // At most 64 IDs. The general block sorter exceeds a debug syscall
    // stack before even comparing the first entry.
    std.sort.insertion(u32, numbers[0..count], {}, std.sort.asc(u32));
    return count;
}

/// Capture both pieces of descriptor state together after pinning the owner.
pub fn descriptor(key: Subject, fd: u32) Error!Descriptor {
    const owner = try retainOwner(key);
    defer owner.release();
    return owner.fd_table.inspect(fd) catch error.NotFound;
}

/// Report the descriptor class without exposing a signal queue.
pub fn isSignalFile(file: *@import("../fs/vfs/file_object.zig").FileObject) bool {
    return @import("signal_file.zig").SignalFile.fromFile(file) != null;
}

/// Pin the current working directory. Null identifies the namespace root.
pub fn cwd(key: Subject) Error!?*v.Vnode {
    const owner = try retainOwner(key);
    defer owner.release();
    const dir = owner.retainCwd();
    if (dir != null) return dir;
    // A null working directory also represents an exited process. A
    // zombie has relinquished its reference to the namespace root.
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (owner.state != .running) return error.NotFound;
    return null;
}

/// Keep a live image's exec data stable across concurrent exec or exit.
/// Zombies still expose their final statistics but have an empty cmdline.
pub fn imageFor(key: Subject) Error!?*Image {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const owner = try ownerLocked(key);
    return if (owner.state == .running) owner.image.retainRoot() else null;
}

/// Sample the implemented soft and hard ceilings under their ownership lock.
pub fn limits(key: Subject, comptime Limits: type) Error!Limits {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const owner = try ownerLocked(key);
    const r = &owner.limits;
    return .{
        .cpu = r.cpu.read(),
        .fsize = r.fsize.read(),
        .data = r.data.read(),
        .stack = r.stack.read(),
        .tasks = r.tasks.read(),
        .nofile = owner.fd_table.limit.read(),
        .mapped = r.mapped.read(),
        .pending = r.pending.read(),
        .nice = r.nice.read(),
    };
}

/// Capture scheduler and signal state under lifecycle protection. Group
/// stat and per-thread stat differ in runtime totals and start times.
pub fn sample(key: Subject, comptime Sample: type, comptime terminal_number: TerminalNumber) Error!Sample {
    var row = Sample{ .pid = key.pid, .tid = if (key.tid == 0) key.pid else key.tid };
    const image = blk: {
        const guard = lock().lock();
        defer lock().unlock(guard);
        const owner = try ownerLocked(key);
        row.setName(owner.name());
        row.ppid = owner.ppid;
        row.pgid = owner.membership.pgid;
        row.sid = owner.membership.sid;
        row.threads = owner.task_count;
        row.fd_capacity = fd_table.max_fds;
        row.umask = owner.creation_mask.load(.monotonic);
        row.started_us = owner.started_us;
        row.children = owner.child_usage.cpu;
        row.shared = owner.signals.queue.available();
        for (&owner.signals.actions, 0..) |*action, i| {
            const bit = @as(u64, 1) << @intCast(i);
            switch (action.handler) {
                p.SIG_IGN => row.ignored |= bit,
                p.SIG_DFL => {},
                else => row.caught |= bit,
            }
        }
        if (owner.controlling_tty) |term| {
            row.tty = terminal_number(term);
            row.foreground = term.foreground_group;
        }
        if (key.tid == 0) row.own = proc.accounting.ownLocked(owner).cpu;
        row.memory.peak_resident = owner.retired_usage.peak_kib * 1024;
        if (owner.state == .zombie) {
            row.state = .zombie;
            row.exit_code = owner.wait_status;
            return row;
        }
        const target = owner.findTaskLocked(row.tid) orelse if (owner.tasks.first) |node| proc.Task.fromNode(node) else null;
        if (target) |task| {
            const placement = scheduler.placement(task.thread);
            row.state = switch (placement.state) {
                .ready, .running => .running,
                else => .sleeping,
            };
            row.cpu = placement.cpu;
            row.allowed = placement.allowed;
            row.policy = proc.scheduling.number(placement.settings.class);
            row.nice = placement.settings.nice;
            row.blocked = task.signals.mask;
            row.pending = task.signals.queue.available();
            if (key.tid != 0) {
                row.started_us = task.started_us;
                row.own = placement.counters;
            }
        }
        if (owner.signals.stopped) row.state = .stopped;
        break :blk owner.image.retainRoot();
    };
    defer image.release();
    row.memory = proc.accounting.imageMemory(image, row.memory.peak_resident);
    return row;
}
