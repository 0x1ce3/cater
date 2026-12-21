//! Userspace monitoring acceptance. Read bounded, caller-owned snapshots,
//! check raw usercopy failures and reap each foreground tool before the next.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.native;
const p = cater.abi.posix;
const monitor = cater.monitor;
const support = @import("test_support.zig");
const assert = support.assert;
const passed = support.passed;
const tool = support.tool;
const capture = support.captureTool;

fn probe(flag: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        capture(&.{ path, flag }, null, 0, expected, true);
}

fn snapshot() void {
    var sys: abi.monitor.System = undefined;
    var rows: [5]abi.monitor.Cpu = @splat(.{ .id = 37 });
    const id = abi.Sys.system_stats;
    const fault = p.negErrno(.EFAULT);
    assert(api.syscall3(id, 1, 0, 0) == fault, "monitor: bad header");
    assert(api.syscall3(id, @intFromPtr(&sys), 1, 1) == fault, "monitor: bad CPU array");
    assert(api.syscall3(id, @intFromPtr(&sys), 1, 0) == 0, "monitor: empty array");
    assert(sys.online == 4 and sys.cpu.ticks > 0 and sys.tasks > 0 and sys.processes > 0, "monitor: totals");
    assert(cater.native.systemStats(&sys, rows[0..1]) == 1 and sys.online == 4 and
        rows[0].id == 0 and rows[1].id == 37 and sys.cpu.totalUs() > rows[0].totalUs(), "monitor: partial");
    assert(api.syscall3(id, @intFromPtr(&sys), @intFromPtr(&rows), std.math.maxInt(u64)) == 4 and
        rows[4].id == 37, "monitor: bounded copy");

    var before: monitor.Snapshot = .{};
    before.read() catch unreachable;
    const a = &before.info;
    var sum: abi.monitor.Cpu = .{};
    for (before.cpus(), 0..) |row, index| {
        assert(row.id == index and row.totalUs() <= a.uptime_us and row.ticks > 0, "monitor: ordered CPU time");
        sum.add(row);
    }
    assert(std.meta.eql(sum, a.cpu) and sum.external > 0 and sum.ipis > 0 and sum.switches > 0, "monitor: exact aggregate");
    assert(a.total_bytes >= a.free_bytes and a.slab_bytes > 0 and a.created >= a.tasks, "monitor: resources");
    assert(a.loads[0] > 0 and a.loads[1] > 0 and a.loads[2] > 0, "monitor: load retained after workers");
    assert(before.find(4) == null, "monitor: absent CPU");

    var info: p.SysInfo = undefined;
    assert(api.sysinfo(&info) == 0 and info.totalram == a.total_bytes and info.mem_unit == 1, "monitor: Linux totals");
    assert(api.nanosleep(&.{ .tv_nsec = 35_000_000 }) == 0, "monitor: pause");
    var after: monitor.Snapshot = .{};
    after.read() catch unreachable;
    const diff = after.info.cpu.delta(a.cpu);
    assert(diff.ticks > 0 and diff.idle_us > 0 and diff.switches > 0 and after.info.uptime_us > a.uptime_us, "monitor: deltas");
    for (after.cpus()) |row| {
        const old = before.find(row.id).?;
        assert(row.totalUs() > old.totalUs() and row.switches >= old.switches, "monitor: CPU sample lifetime");
    }
}

fn tools() void {
    tool(&.{"/bin/uptime"}, 0, "runnable  load ");
    tool(&.{ "/bin/uptime", "-p" }, 0, "h ");
    tool(&.{ "/bin/uptime", "-z" }, 2, "usage: uptime");
    tool(&.{"/bin/free"}, 0, "KiB");
    tool(&.{ "/bin/free", "-b" }, 0, "Bytes");
    tool(&.{ "/bin/free", "-m" }, 0, "MiB");
    tool(&.{ "/bin/free", "-h" }, 0, "Memory");
    tool(&.{ "/bin/free", "-k", "-m" }, 2, "usage: free");
    tool(&.{ "/bin/vmstat", "30ms", "3" }, 0, "irq/s   ctx/s");
    tool(&.{ "/bin/vmstat", "1", "0" }, 2, "usage: vmstat");
    tool(&.{ "/bin/vmstat", "0" }, 2, "usage: vmstat");
}

fn top() void {
    const cmd = "/bin/top";
    tool(&.{ cmd, "-b1n1", "-d", "40ms" }, 0, "CPU3 ");
    tool(&.{ cmd, "-bmp0", "-d.02", "-n2" }, 0, " top\n\nup ");
    tool(&.{ cmd, "-p1", "-d10ms" }, 0, " utest\n");
    tool(&.{ cmd, "-n0" }, 2, "usage: top");
    tool(&.{ cmd, "-b", "-p", "2147483647" }, 1, "NoSuchProcess");
    tool(&.{ cmd, "-b", "-l", "0" }, 2, "usage: top");
}

fn busybox() void {
    inline for (.{ "/bin/busybox", "/usr/bin/busybox" }) |bb| {
        capture(&.{ bb, "nproc" }, null, 0, "4\n", true);
        tool(&.{ bb, "uptime" }, 0, "load average:");
        tool(&.{ bb, "free" }, 0, "buff/cache");
        tool(&.{ bb, "top", "-bn1" }, 0, "/bin/utest");
    }
}

/// Exercise readers and monitoring commands after the process inspection suites.
pub fn run() void {
    probe("--system-info", "musl uptime, loads, interrupts and CPU records passed\n");
    cater.io.writeAll(1, passed(142) ++ "System records, uptime, CPU ticks and interrupt counts\n");
    probe("--system-cpu", "musl four-core work, priority buckets and load averages passed\n");
    cater.io.writeAll(1, passed(143) ++ "System CPU load, four pinned workers, priorities and exit\n");
    probe("--system-memory", "musl memory pressure, shared cache, eviction and release passed\n");
    cater.io.writeAll(1, passed(144) ++ "System memory, RAM pressure, shared FAT32 cache and eviction\n");
    probe("--system-churn", "musl concurrent counters, migration and process turnover passed\n");
    cater.io.writeAll(1, passed(145) ++ "System counter concurrency, migration and short-lived processes\n");
    snapshot();
    cater.io.writeAll(1, passed(146) ++ "Native system counters, CPU arrays, partial buffers and copy errors\n");
    tools();
    cater.io.writeAll(1, passed(147) ++ "System tools, uptime, memory units and interval statistics\n");
    top();
    cater.io.writeAll(1, passed(148) ++ "Process monitor, PID filtering, batch and per-CPU rows\n");
    busybox();
    cater.io.writeAll(1, passed(149) ++ "BusyBox system tools, load averages, memory, CPU count and process monitor\n");
}
