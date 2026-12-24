//! Layer 3 procfs observations. Only numeric identities escape directory
//! enumeration. Pin processes, files or images across independent locks.
//! Never format text, take the VM lock or drop a last reference under the
//! process lifecycle lock.

const std = @import("std");
const proc = @import("../../process/process.zig");
const fd_table = @import("../../process/fd_table.zig");
const Image = @import("../../process/image.zig").Image;
const scheduler = @import("../../core/sched/scheduler.zig");
const tty = @import("../../tty/pty.zig");
const v = @import("../vfs/vnode.zig");
const p = @import("cater_abi").posix;
const Key = @import("key.zig").Key;
const records = @import("records.zig");
const lock = proc.lifecycleLock;
const Error = v.VfsError;

fn ownerLocked(key: Key) Error!*proc.Process {
    const owner = proc.findLocked(key.pid) orelse return error.NotFound;
    if (key.tid != 0 and owner.findTaskLocked(key.tid) == null) return error.NotFound;
    return owner;
}

fn retainOwner(key: Key) Error!*proc.Process {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const owner = try ownerLocked(key);
    owner.retain();
    return owner;
}

/// Reject stale parents even when looking up a fixed child name.
pub fn check(key: Key) Error!void {
    if (key.pid == 0) return;
    const guard = lock().lock();
    defer lock().unlock(guard);
    _ = try ownerLocked(key);
}

/// Support numeric TID aliases without listing them in the procfs root.
pub fn numeric(id: u32) Error!Key {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (proc.findLocked(id) != null) return .{ .kind = .process, .pid = id };
    const task = proc.findTaskLocked(id) orelse return error.NotFound;
    return .{ .kind = .thread, .pid = task.process.pid, .tid = id };
}

/// A per-open bound for all dynamic directories.
pub const capacity = @max(proc.max_processes, proc.max_tasks, fd_table.max_fds);

/// Snapshot published numbers. Subsequent child walks revalidate the IDs.
pub fn members(key: Key, numbers: *[capacity]u32) Error!usize {
    var count: usize = 0;
    switch (key.kind) {
        .root => {
            const guard = lock().lock();
            defer lock().unlock(guard);
            for (proc.tableLocked()) |entry| {
                const owner = entry orelse continue;
                if (owner.state == .detached) continue;
                numbers[count] = owner.pid;
                count += 1;
            }
        },
        .task => {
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
        .fd, .fdinfo => {
            const owner = try retainOwner(key);
            defer owner.release();
            return owner.fd_table.listNumbers(numbers[0..fd_table.max_fds]);
        },
        else => try check(key),
    }
    // At most 64 IDs. The general block sorter exceeds a debug syscall
    // stack before even comparing the first entry.
    std.sort.insertion(u32, numbers[0..count], {}, std.sort.asc(u32));
    return count;
}

/// Capture both pieces of descriptor state together after pinning the owner.
pub fn descriptor(key: Key) Error!fd_table.Descriptor {
    const owner = try retainOwner(key);
    defer owner.release();
    return owner.fd_table.inspect(key.fd) catch error.NotFound;
}

/// Pin the current working directory. Null identifies the namespace root.
pub fn cwd(key: Key) Error!?*v.Vnode {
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
pub fn imageFor(key: Key) Error!?*Image {
    const guard = lock().lock();
    defer lock().unlock(guard);
    const owner = try ownerLocked(key);
    return if (owner.state == .running) owner.image.retainRoot() else null;
}

/// Sample the implemented soft and hard ceilings under their ownership lock.
pub fn limits(key: Key) Error!records.Limits {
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
pub fn sample(key: Key) Error!records.Sample {
    var row = records.Sample{ .pid = key.pid, .tid = if (key.tid == 0) key.pid else key.tid };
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
            row.tty = tty.deviceNumberLocked(term);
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
