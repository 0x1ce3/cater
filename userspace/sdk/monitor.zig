//! Userspace monitor SDK. All buffers belong to the caller. Compare samples
//! by logical CPU ID and full PID because the live sets can change at any time.

const native = @import("native.zig");
const api = @import("posix.zig");
const abi = @import("cater_abi");
const types = abi.native.monitor;

/// System totals without allocating a CPU table.
pub fn totals() !types.System {
    var info: types.System = undefined;
    if (native.systemStats(&info, &.{}) != 0) return error.SnapshotFailed;
    return info;
}

/// A bounded snapshot of all online CPUs. The kernel publishes rows in ID order.
pub const Snapshot = struct {
    info: types.System = .{},
    rows: [types.cpu_capacity]types.Cpu = undefined,

    /// Refresh all counters with one system call.
    pub fn read(self: *Snapshot) !void {
        const n = native.systemStats(&self.info, &self.rows);
        if (n < 0 or n > self.rows.len or n != self.info.online) return error.SnapshotFailed;
    }

    /// Return only the initialized rows of a successful sample.
    pub fn cpus(self: *const Snapshot) []const types.Cpu {
        return self.rows[0..self.info.online];
    }

    /// Find a previous sample even for a noncontiguous set of online CPUs.
    pub fn find(self: *const Snapshot, id: u32) ?types.Cpu {
        for (self.cpus()) |row| if (row.id == id) return row;
        return null;
    }
};

/// CPU time charged to the process including threads that have already exited.
/// The target may have disappeared since the last process table query.
pub fn processMicros(pid: u32) ?u64 {
    const clock = abi.posix.usage.CpuClock.encode(pid, false) catch return null;
    var ts: abi.posix.Timespec = undefined;
    if (api.clockGettime(clock, &ts) != 0) return null;
    return ts.waitMicros() catch null;
}
