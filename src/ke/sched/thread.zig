//! Kernel Thread Control Block (TCB) and guard-paged stack allocation.
//!
//! Each spawned kernel thread owns a 16 KiB anonymous `VmObject` stack mapped
//! into `kernelVmar` behind a 4 KiB unmapped hardware guard page, guaranteeing
//! deterministic Page Fault detection on kernel stack overflow.

const std = @import("std");
const mem = std.mem;
const addr = @import("../../mm/addr.zig");
const vmo_mod = @import("../../mm/vmo.zig");
const mm_kernel = @import("../../mm/kernel_space.zig");
const hal = @import("../../hal/hal.zig");
const ob = @import("../../ob/object.zig");

/// Default usable stack size per kernel thread (16 KiB).
pub const default_stack_size: usize = 16 * 1024;
/// Unmapped hardware guard page placed immediately below every kernel thread stack.
pub const stack_guard_size: usize = addr.page_size;
/// Default preemptive time slice in timer ticks (5 ticks = 50 ms at 100 Hz).
pub const default_time_slice: u32 = 5;

/// Kernel thread entry function signature.
pub const EntryFn = *const fn (arg: usize) void;

/// Scheduling lifecycle state of a kernel thread.
pub const ThreadState = enum(u8) {
    ready,
    running,
    blocked,
    sleeping,
    waiting_io,
    exited,
};

var next_tid: std.atomic.Value(u64) = .init(1);

/// Kernel Thread Control Block (`ob.ObjectType.thread`).
pub const Thread = struct {
    /// Unified intrusive kernel object header.
    header: ob.ObjectHeader,
    /// Globally unique Thread ID.
    tid: u64,
    /// Human-readable debug name (truncated to 24 bytes).
    name_buf: [24]u8 = @splat(0),
    name_len: u8 = 0,
    /// Current lifecycle state (protected by owning CPU's `RunQueue.lock`).
    state: ThreadState = .ready,
    /// Assigned logical CPU index owning this thread's runqueue.
    home_cpu: u32 = 0,
    /// True for per-CPU idle threads (never enqueued in ready_list).
    is_idle: bool = false,
    /// Saved kernel stack pointer during context switches (`hal.Context.switchContext`).
    saved_sp: usize = 0,
    /// Top of usable kernel stack below the 16-byte saved-kernel-`tp` header (`raw_top - 16`).
    kernel_stack_top: usize = 0,
    /// Remaining preemption ticks before yielding the CPU.
    slice_remaining: u32 = default_time_slice,
    /// Charged while scheduled, serialized by this thread's home run queue.
    runtime: @import("runtime.zig").Runtime = .{},
    /// Caller-owned event counters. Only this thread samples or updates them.
    io_stats: @import("../../abi/native.zig").IoStats = .{},
    /// The process executive publishes interruption before notifying I/O waiters.
    io_interrupted: std.atomic.Value(bool) = .init(false),
    /// Set by the winning deadline under this thread's home run queue.
    io_expired: bool = false,
    /// Monotonic deadline for sleep or a timed I/O wait.
    wake_deadline_us: u64 = 0,
    /// Backing stack `VmObject` (`null` for BSP bootstrap idle thread running on boot stack).
    stack_vmo: ?*vmo_mod.VmObject = null,
    /// Virtual base address of the mapped stack (above the unmapped guard page).
    stack_base: addr.VirtAddr = addr.VirtAddr.fromInt(0),
    /// Opaque pointer to the Layer-3 user thread context (`null` for kernel-only threads).
    user_context: ?*anyopaque = null,
    /// Active hardware user page-table root for user threads (`null` for kernel/idle threads).
    user_pt_root: ?hal.Mmu.PageTableRoot = null,
    /// Initial U-mode `TrapFrame` consumed once by `userThreadBootstrap`.
    initial_user_frame: hal.Trap.TrapFrame = std.mem.zeroes(hal.Trap.TrapFrame),
    /// True while this thread's kernel stack is actively executing on a CPU (guards safe SMP reaping).
    on_cpu: std.atomic.Value(bool) = .init(false),
    /// Intrusive node linking this thread into its CPU's `RunQueue.ready_list` or `sleep_list`.
    rq_node: std.DoublyLinkedList.Node = .{},
    /// Intrusive node linking this thread into a `WaitQueue` while blocked.
    wait_node: std.DoublyLinkedList.Node = .{},

    /// Returns the thread's debug name slice.
    pub fn name(self: *const Thread) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyNoop,
    };

    fn destroyNoop(_: *ob.ObjectHeader) void {}

    /// Creates a per-CPU idle thread control block (runs on the CPU's current stack).
    pub fn createIdle(allocator: mem.Allocator, cpu_id: u32) !*Thread {
        const t = try allocator.create(Thread);
        t.* = .{
            .header = ob.ObjectHeader.init(.thread, &object_vtable),
            .tid = next_tid.fetchAdd(1, .monotonic),
            .state = .running,
            .home_cpu = cpu_id,
            .is_idle = true,
            .on_cpu = .init(true),
        };
        t.setName("idle");
        return t;
    }

    /// Allocates a new kernel thread backed by a 16 KiB VMO stack with a 4 KiB unmapped guard page.
    pub fn createKernel(
        allocator: mem.Allocator,
        thread_name: []const u8,
        entry_fn: EntryFn,
        arg: usize,
        home_cpu: u32,
    ) !*Thread {
        const t = try allocator.create(Thread);
        errdefer allocator.destroy(t);

        const stack_vmo = try vmo_mod.VmObject.createAnonymous(allocator, default_stack_size);
        errdefer stack_vmo.release();

        const stack_base = try mm_kernel.kernelVmar().mapVmo(
            stack_vmo,
            hal.mmu_types.PageFlags.kernel_rw,
            stack_guard_size,
        );
        errdefer mm_kernel.kernelVmar().unmap(stack_base, stack_guard_size) catch {};

        // Reserve 16 bytes at the top of every kernel stack for the U-mode trap `tp` save slot.
        const trap_stack_top: usize = @as(usize, @intCast(stack_base.add(default_stack_size).value)) - 16;
        const initial_sp = hal.Context.initKernelStack(trap_stack_top, entry_fn, arg);

        t.* = .{
            .header = ob.ObjectHeader.init(.thread, &object_vtable),
            .tid = next_tid.fetchAdd(1, .monotonic),
            .state = .ready,
            .home_cpu = home_cpu,
            .is_idle = false,
            .saved_sp = initial_sp,
            .kernel_stack_top = trap_stack_top,
            .slice_remaining = default_time_slice,
            .stack_vmo = stack_vmo,
            .stack_base = stack_base,
        };
        t.setName(thread_name);
        return t;
    }

    /// Allocates a user-mode thread attached to `user_context` and `pt_root` entering U-mode via `initial_frame`.
    pub fn createUser(
        allocator: mem.Allocator,
        thread_name: []const u8,
        user_context: *anyopaque,
        pt_root: hal.Mmu.PageTableRoot,
        initial_frame: hal.Trap.TrapFrame,
        bootstrap_fn: EntryFn,
        home_cpu: u32,
    ) !*Thread {
        const t = try createKernel(allocator, thread_name, bootstrap_fn, 0, home_cpu);
        t.user_context = user_context;
        t.user_pt_root = pt_root;
        t.initial_user_frame = initial_frame;
        return t;
    }

    /// Unwind a failed user-thread creation before publishing it to any CPU.
    pub fn discardUnstarted(self: *Thread, allocator: mem.Allocator) void {
        std.debug.assert(self.state == .ready and !self.on_cpu.load(.monotonic));
        self.state = .exited;
        self.destroyExited(allocator);
    }

    /// Waits until no CPU is executing on `self`'s kernel stack, then frees its stack and TCB.
    pub fn destroyExited(self: *Thread, allocator: mem.Allocator) void {
        while (self.on_cpu.load(.acquire)) {
            hal.Cpu.pause();
        }
        // The final switch publishes .exited before its release of on_cpu.
        std.debug.assert(self.state == .exited);
        if (self.stack_vmo) |vmo| {
            mm_kernel.kernelVmar().unmap(self.stack_base, stack_guard_size) catch {};
            vmo.release();
            self.stack_vmo = null;
        }
        allocator.destroy(self);
    }

    fn setName(self: *Thread, label: []const u8) void {
        const n = @min(label.len, self.name_buf.len);
        @memcpy(self.name_buf[0..n], label[0..n]);
        self.name_len = @intCast(n);
    }
};
