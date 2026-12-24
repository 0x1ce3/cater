//! Layer 3 process resource limits. Only the process lifecycle lock can
//! change a limit pair. Data paths read the active ceiling atomically so
//! descriptor allocation and filesystem operations take no extra locks.

const std = @import("std");
const footprint = @import("../memory/footprint.zig");
const p = @import("cater_abi").posix;
const infinity = p.RLIM_INFINITY;

/// The hard ceiling and soft value are observed together under the
/// lifecycle lock. A single resource acquisition needs only the soft value.
pub const Setting = struct {
    soft: std.atomic.Value(u64) = .init(infinity),
    hard: u64 = infinity,

    /// Initialize a resource with a fixed implementation capacity.
    pub fn capped(n: u64) Setting {
        return .{ .soft = .init(n), .hard = n };
    }

    /// Sample once at the start of a bounded operation.
    pub fn current(self: *const Setting) u64 {
        return self.soft.load(.acquire);
    }

    /// Sample both values while holding the process lifecycle lock.
    pub fn read(self: *const Setting) p.Rlimit {
        return .{ .rlim_cur = self.current(), .rlim_max = self.hard };
    }

    /// Inherit a previously validated pair under the lifecycle lock.
    pub fn set(self: *Setting, next: p.Rlimit) void {
        self.hard = next.rlim_max;
        self.soft.store(next.rlim_cur, .release);
    }

    /// Check the hard ceiling before updating a limit pair.
    pub fn exchange(self: *Setting, next: ?p.Rlimit) !p.Rlimit {
        const old = self.read();
        if (next) |value| {
            if (value.rlim_cur > value.rlim_max) return error.InvalidArgument;
            if (value.rlim_max > self.hard) return error.RaiseLimit;
            self.set(value);
        }
        return old;
    }
};

/// Resource limits belong to the process, even during vfork.
/// The descriptor ceiling lives on its allocation table.
pub const Limits = struct {
    cpu: Setting = .{},
    fsize: Setting = .{},
    // A process may opt into restoring its initial weight, never a boost.
    nice: Setting = .{ .soft = .init(0), .hard = 20 },
    tasks: Setting = .{},
    pending: Setting = .{},
    mapped: Setting = .{},
    data: Setting = .{},
    stack: Setting = .{ .soft = .init(footprint.default_stack), .hard = footprint.max_stack },

    /// Capture ceilings for one VM operation, including an unpublished exec.
    pub fn memory(self: *const Limits) footprint.Budget {
        return .{ .mapped = self.mapped.current(), .data = self.data.current(), .stack = self.stack.current() };
    }
};
