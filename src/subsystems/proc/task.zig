//! Layer 3 user thread state. The process lifecycle lock protects membership
//! and pending signals. Only the running task touches its syscall scratch,
//! restart data and exit pointers. Free the TCB only after its final switch.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const scheduler = @import("../../ke/sched/scheduler.zig");
const Process = @import("process.zig").Process;
const signals = @import("signals.zig");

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
        task.* = .{ .process = p, .tid = tid, .thread = thread, .started_us = @import("../../ke/time.zig").uptimeUs() };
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
