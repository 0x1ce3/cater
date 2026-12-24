//! Freestanding userspace threads. The owner keeps the Thread and argument
//! alive at stable addresses until join returns. Each worker has a private
//! guarded stack. The kernel clears the completion word after leaving it.

const std = @import("std");
const api = @import("posix.zig");
const abi = @import("cater_abi").posix;
const guard = 4096;
const stack_bytes = 64 * 1024;
const mapping = guard + stack_bytes;

extern fn _cater_clone(flags: u64, top: u64, tid: *u32, trampoline: *const fn (*Thread) callconv(.c) void, context: *Thread) callconv(.c) i64;

/// One owner may start and then join a worker. Do not copy a live Thread.
pub const Thread = struct {
    /// The child's TID remains available to the owner until join.
    id: u32 = 0,
    live: u32 = 0,
    base: u64 = 0,
    entry: *const fn (usize) usize = undefined,
    arg: usize = 0,
    result: std.atomic.Value(usize) = .init(0),

    fn run(self: *Thread) callconv(.c) void {
        self.result.store(self.entry(self.arg), .release);
    }

    /// Create a worker with a 64 KiB stack and an inaccessible guard page.
    /// A failed creation releases its mapping and leaves this object reusable.
    pub fn start(self: *Thread, entry: *const fn (usize) usize, arg: usize) error{ Busy, NoMemory, CloneFailed }!void {
        if (self.base != 0) return error.Busy;
        const address = api.mmap(0, mapping, abi.PROT_NONE, abi.MAP_PRIVATE | abi.MAP_ANONYMOUS, -1, 0);
        if (address < 0) return error.NoMemory;
        const base: u64 = @intCast(address);
        errdefer _ = api.munmap(base, mapping);
        if (api.mprotect(base + guard, stack_bytes, abi.PROT_READ | abi.PROT_WRITE) != 0) return error.NoMemory;
        self.* = .{ .base = base, .entry = entry, .arg = arg };
        const flags = abi.Clone.thread | abi.Clone.parent_settid | abi.Clone.child_cleartid;
        const tid = _cater_clone(flags, base + mapping, &self.live, run, self);
        if (tid < 0) {
            self.* = .{};
            return error.CloneFailed;
        }
        self.id = @intCast(tid);
    }

    /// Wait for the kernel's exit store. A signal or early completion can
    /// interrupt the wait, so always check the actual word again.
    pub fn join(self: *Thread) error{ NotStarted, SelfJoin, WaitFailed, UnmapFailed }!usize {
        if (self.base == 0) return error.NotStarted;
        if (api.gettid() == self.id) return error.SelfJoin;
        while (true) {
            const tid = @atomicLoad(u32, &self.live, .acquire);
            if (tid == 0) break;
            const rc = api.futexWait(&self.live, tid, null);
            if (rc < 0 and rc != abi.negErrno(.EAGAIN) and rc != abi.negErrno(.EINTR)) return error.WaitFailed;
        }
        const result = self.result.load(.acquire);
        if (api.munmap(self.base, mapping) != 0) return error.UnmapFailed;
        self.* = .{};
        return result;
    }
};
