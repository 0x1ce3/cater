//! Layer 3 Process Executive (`Process`), lifecycle management, and U-mode fault containment.
//!
//! Coordinates isolated U-mode processes embedding `ob.ObjectHeader`
//! (`ObjectType.process`), pairing per-process `mm.AddressSpace` (CoW),
//! POSIX `FdTable`, capability `HandleTable`, ELF64 `spawnFromVfs` / `execveFromVfs`,
//! Copy-on-Write `forkCow`, zombie reaping (`wait4`), and hardware trap-level
//! U-mode fault containment so faulting user code never panics the kernel.

const std = @import("std");
const mem = std.mem;
const hal = @import("../../hal/hal.zig");
const ob = @import("../../ob/object.zig");
const ob_handle = @import("../../ob/handle.zig");
const mm_as = @import("../../mm/address_space.zig");
const mm_slab = @import("../../mm/slab.zig");
const usercopy = @import("../../mm/usercopy.zig");
const mm_addr = @import("../../mm/addr.zig");
const log = @import("../../ke/log.zig");
const spinlock = @import("../../ke/sync/spinlock.zig");
const wait_queue = @import("../../ke/sync/wait_queue.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const posix_abi = @import("../../abi/posix.zig");
const vfs = @import("../vfs/mod.zig");
const fd_table_mod = @import("fd_table.zig");
const elf_loader = @import("elf_loader.zig");

pub const FdTable = fd_table_mod.FdTable;

/// Maximum simultaneously active + unreaped zombie processes.
pub const max_processes: usize = 64;

/// Process execution lifecycle state.
pub const ProcessState = enum(u8) {
    running = 0,
    zombie = 1,
};

/// Result returned by `wait4`.
pub const WaitResult = struct {
    pid: u32,
    wstatus: i32,
};

/// Errors returned by process management operations.
pub const ProcError = error{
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
    name_buf: [32]u8 = @splat(0),
    name_len: u8 = 0,
    state: ProcessState = .running,
    /// Linux-encoded `wait4` exit/signal status (`(code & 0xFF) << 8` or `sig & 0x7F`).
    wait_status: i32 = 0,
    // Only the process's single user thread reads and updates these fields.
    signal_mask: u64 = 0,
    creation_mask: u32 = 0o022,
    clear_child_tid: u64 = 0,
    io_scratch: ?*[4096]u8 = null,
    address_space: *mm_as.AddressSpace,
    file_mappings: @import("file_mappings.zig").FileMappings = .{},
    fd_table: FdTable,
    handle_table: ob_handle.HandleTable,
    cwd_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle),
    cwd: ?*vfs.Vnode = null,
    main_thread: ?*scheduler.Thread = null,
    /// Wait queue woken whenever any direct child of this process enters `.zombie`.
    child_exit_wq: wait_queue.WaitQueue = .{},

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyFromHeader,
    };

    /// Borrow a page for one synchronous syscall. The sole user thread owns
    /// this buffer across sleeps and migration. Nested IRQs never borrow it.
    pub fn ioBuffer(self: *Process) error{OutOfMemory}!*[4096]u8 {
        if (self.io_scratch) |page| return page;
        const page = try self.allocator.create([4096]u8);
        self.io_scratch = page;
        return page;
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
        if (self.main_thread) |t| {
            t.destroyExited(alloc);
            self.main_thread = null;
        }
        if (self.io_scratch) |page| alloc.destroy(page);
        self.address_space.destroy();
        alloc.destroy(self);
    }
};

var proc_table_lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.object_handle);
var proc_table: [max_processes]?*Process = @splat(null);
var next_pid: std.atomic.Value(u32) = .init(1);

/// Returns the `*Process` owning the currently executing thread, or `null` for kernel threads.
pub fn current() ?*Process {
    const ptr = scheduler.currentThread().process_ptr orelse return null;
    return @ptrCast(@alignCast(ptr));
}

/// Returns the number of live (running + zombie) processes in the global table.
pub fn activeCount() u32 {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    var count: u32 = 0;
    for (proc_table) |slot| {
        if (slot != null) count += 1;
    }
    return count;
}

/// Resets the PID counter back to 1 when no processes are registered (used before launching PID 1).
pub fn resetPidCounterIfEmpty() void {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    for (proc_table) |slot| {
        if (slot != null) return;
    }
    next_pid.store(1, .release);
}

/// Spawns a new U-mode process directly from an ELF64 executable stored in VFS.
pub fn spawnFromVfs(
    parent: ?*Process,
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
) ProcError!*Process {
    const gpa = mm_slab.allocator();
    const base_cwd = if (parent) |p| p.retainCwd() else null;
    defer if (base_cwd) |dir| dir.release();

    const elf_bytes = try vfs.readFileAlloc(gpa, base_cwd, path);
    defer gpa.free(elf_bytes);

    const as = try mm_as.AddressSpace.create(gpa);
    errdefer as.destroy();

    const effective_argv: []const []const u8 = if (argv.len > 0) argv else &.{path};
    const loaded = try elf_loader.loadIntoAddressSpace(as, elf_bytes, path, effective_argv, envp);

    const proc = try gpa.create(Process);
    errdefer gpa.destroy(proc);

    var htab = ob_handle.HandleTable.init(gpa);
    htab.setIrqHooks(hal.Cpu.saveAndDisableIrq, hal.Cpu.restoreIrq);

    proc.* = .{
        .header = ob.ObjectHeader.init(.process, &Process.object_vtable),
        .allocator = gpa,
        .pid = next_pid.fetchAdd(1, .monotonic),
        .ppid = if (parent) |p| p.pid else 0,
        .creation_mask = if (parent) |p| p.creation_mask else 0o022,
        .signal_mask = if (parent) |p| p.signal_mask else 0,
        .address_space = as,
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

    try registerProcess(proc);
    errdefer unregisterProcess(proc);

    const initial_frame = hal.Trap.initUserFrame(loaded.entry_pc, loaded.user_sp, 0);
    const thread = try scheduler.spawnUserThread(
        proc.name(),
        @ptrCast(proc),
        as.pt_root,
        initial_frame,
        null,
    );
    proc.main_thread = thread;
    return proc;
}

/// Spawns a minimal synthetic U-mode process executing raw machine code (for kernel self-tests).
pub fn spawnRawUmodeTest(name_label: []const u8, code_bytes: []const u8) ProcError!*Process {
    const gpa = mm_slab.allocator();
    const as = try mm_as.AddressSpace.create(gpa);
    errdefer as.destroy();

    const code_va: u64 = 0x0000_0000_0040_0000;
    const stack_va: u64 = 0x0000_0000_0050_0000;
    try as.mapSegmentZeroed(code_va, mm_addr.page_size, true, false, true);
    try as.writeInitialImageBytes(code_va, code_bytes);
    try as.mapSegmentZeroed(stack_va, mm_addr.page_size, true, true, false);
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
        .address_space = as,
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

    try registerProcess(proc);
    errdefer unregisterProcess(proc);

    const frame = hal.Trap.initUserFrame(code_va, stack_va + mm_addr.page_size - 16, 0);
    const thread = try scheduler.spawnUserThread(
        proc.name(),
        @ptrCast(proc),
        as.pt_root,
        frame,
        null,
    );
    proc.main_thread = thread;
    return proc;
}

/// Clones `parent` via Copy-on-Write (`fork`/`clone`), returning the child's PID to the parent.
pub fn forkCow(parent: *Process, parent_frame: *const hal.Trap.TrapFrame) ProcError!u32 {
    const gpa = mm_slab.allocator();
    const child_as = try parent.address_space.cloneCow();
    errdefer child_as.destroy();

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
        .creation_mask = parent.creation_mask,
        .signal_mask = parent.signal_mask,
        .address_space = child_as,
        .fd_table = FdTable.init(),
        .handle_table = child_htab,
    };
    child.setName(parent.name());
    child.cwd = parent.retainCwd();
    errdefer child.setCwd(null);
    try child.file_mappings.clone(gpa, &parent.file_mappings);
    errdefer child.file_mappings.clear(child_as);
    child.fd_table.cloneFrom(&parent.fd_table);
    errdefer child.fd_table.closeAll();

    try registerProcess(child);
    errdefer unregisterProcess(child);

    const child_frame = hal.Trap.cloneForkFrame(parent_frame);
    const child_thread = try scheduler.spawnUserThread(
        child.name(),
        @ptrCast(child),
        child_as.pt_root,
        child_frame,
        null,
    );
    child.main_thread = child_thread;
    return child.pid;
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

    const elf_bytes = try vfs.readFileAlloc(gpa, cwd, path);
    defer gpa.free(elf_bytes);

    const new_as = try mm_as.AddressSpace.create(gpa);
    errdefer new_as.destroy();

    const effective_argv: []const []const u8 = if (argv.len > 0) argv else &.{path};
    const loaded = try elf_loader.loadIntoAddressSpace(new_as, elf_bytes, path, effective_argv, envp);

    try proc.file_mappings.sync(0, mm_as.user_va_max);
    proc.file_mappings.clear(proc.address_space);

    // Point of no return: swap address space, activate new satp, close O_CLOEXEC fds, reset trap frame.
    const old_as = proc.address_space;
    proc.address_space = new_as;
    proc.clear_child_tid = 0;
    const cur_thread = scheduler.currentThread();
    cur_thread.user_pt_root = new_as.pt_root;
    new_as.pt_root.activate();

    proc.fd_table.closeOnExec();
    proc.setName(path);
    frame.* = hal.Trap.initUserFrame(loaded.entry_pc, loaded.user_sp, 0);

    old_as.destroy();
}

/// Terminates the current user process with normal exit status `exit_code`.
pub fn exitCurrent(exit_code: i32) noreturn {
    const wstatus: i32 = (exit_code & 0xFF) << 8;
    terminateCurrent(wstatus);
}

/// Terminates the current user process due to an unhandled U-mode fault signal `sig`.
pub fn exitCurrentSignal(sig: i32) noreturn {
    const wstatus: i32 = sig & 0x7F;
    terminateCurrent(wstatus);
}

fn terminateCurrent(wstatus: i32) noreturn {
    const proc = current() orelse @panic("exitCurrent called from non-user kernel thread");

    // A fatal U-mode exception enters with IRQs masked. The user context
    // cannot resume, so writeback may run as ordinary preemptible work.
    if (proc.clear_child_tid != 0 or proc.file_mappings.ranges.items.len != 0) {
        hal.Cpu.enableIrq();
        // Linux ignores a failed store during exit. The mapping may already
        // be gone. There are no other threads in this address space to wake.
        if (proc.clear_child_tid != 0) {
            const zero: u32 = 0;
            usercopy.writeUserValue(u32, proc.address_space, proc.clear_child_tid, &zero) catch {};
        }
        if (proc.file_mappings.ranges.items.len != 0) proc.file_mappings.finish(proc.address_space);
    }

    // Release all user resources before transitioning to zombie.
    proc.setCwd(null);
    proc.fd_table.closeAll();
    proc.handle_table.deinit();

    {
        const guard = proc_table_lock.lock();
        proc.wait_status = wstatus;
        proc.state = .zombie;

        // Reparent any living/zombie children to PID 1 (init) and wake init if any are zombies.
        var init_proc: ?*Process = null;
        var reparented_zombie = false;
        for (proc_table) |maybe_p| {
            const p = maybe_p orelse continue;
            if (p.pid == 1 and p != proc) init_proc = p;
        }
        for (proc_table) |maybe_p| {
            const p = maybe_p orelse continue;
            if (p.ppid == proc.pid) {
                p.ppid = 1;
                if (p.state == .zombie) reparented_zombie = true;
            }
        }
        if (reparented_zombie) {
            if (init_proc) |init_p| {
                _ = init_p.child_exit_wq.wakeAll();
            }
        }

        // Wake direct parent waiting in `wait4`.
        for (proc_table) |maybe_p| {
            const p = maybe_p orelse continue;
            if (p.pid == proc.ppid) {
                _ = p.child_exit_wq.wakeAll();
                break;
            }
        }
        // A parent can now remove the zombie and wait for on_cpu to clear.
        // A preemption here would also clear on_cpu, even though this thread
        // was still runnable and would later resume on the reclaimed stack.
        proc_table_lock.unlockKeepIrqDisabled(guard);
    }

    scheduler.exitCurrentThread();
}

/// Waits for and reaps a child process matching `target_pid` (`-1` = any child, `> 0` = exact PID).
pub fn wait4(parent: *Process, target_pid: i32, no_hang: bool) ProcError!WaitResult {
    while (true) {
        const guard = proc_table_lock.lock();

        var has_matching_child = false;
        var reaped_proc: ?*Process = null;
        var reaped_pid: u32 = 0;
        var reaped_status: i32 = 0;

        for (&proc_table) |*slot| {
            const child = slot.* orelse continue;
            if (child.ppid != parent.pid) continue;
            if (target_pid > 0 and child.pid != @as(u32, @intCast(target_pid))) continue;

            has_matching_child = true;
            if (child.state == .zombie) {
                reaped_proc = child;
                reaped_pid = child.pid;
                reaped_status = child.wait_status;
                slot.* = null;
                break;
            }
        }

        if (reaped_proc) |zombie| {
            proc_table_lock.unlock(guard);
            // Release table reference outside lock -> awaits `on_cpu == false` and frees stack + AddressSpace.
            zombie.release();
            return .{
                .pid = reaped_pid,
                .wstatus = reaped_status,
            };
        }

        if (!has_matching_child) {
            proc_table_lock.unlock(guard);
            return error.NoChild;
        }

        if (no_hang) {
            proc_table_lock.unlock(guard);
            return .{ .pid = 0, .wstatus = 0 };
        }

        parent.child_exit_wq.sleepLocked(&proc_table_lock, guard);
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
        if (proc.address_space.fault(info.fault_addr, info.kind == .page_fault_write, info.kind == .page_fault_exec)) {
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
        log.warn(
            .proc,
            "U-mode fault containment: terminating pid={d} ({s}) sig={d} kind={s} sepc=0x{x:0>16} stval=0x{x:0>16}",
            .{ proc.pid, proc.name(), sig, @tagName(info.kind), info.instruction_ptr, info.fault_addr },
        );
        exitCurrentSignal(sig);
    }

    return false;
}

fn registerProcess(proc: *Process) ProcError!void {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    for (&proc_table) |*slot| {
        if (slot.* == null) {
            slot.* = proc;
            return;
        }
    }
    return error.ProcessTableFull;
}

fn unregisterProcess(proc: *Process) void {
    const guard = proc_table_lock.lock();
    defer proc_table_lock.unlock(guard);
    for (&proc_table) |*slot| {
        if (slot.* == proc) {
            slot.* = null;
            return;
        }
    }
}
