//! Userspace process viewer. Capture one bounded snapshot before sorting
//! and formatting. Per-process CPU and memory queries may race a reap.

const std = @import("std");
const cater = @import("cater");
const abi = cater.abi.native;
const api = cater.posix;
const scheduling = @import("sched_command.zig");
const io = cater.io;

const usage = "usage: ps [-t] [-m|-L] [-p pid | -g pgid | -s sid]\n";
const Filter = enum { all, pid, group, session };

fn byPid(_: void, left: abi.ProcessInfo, right: abi.ProcessInfo) bool {
    return left.pid < right.pid;
}

fn cpuTime(pid: u32, buf: *[32]u8) []const u8 {
    const clock = cater.abi.posix.usage.CpuClock.encode(pid, false) catch return "-";
    var ts: cater.abi.posix.Timespec = undefined;
    if (api.clockGettime(clock, &ts) != 0) return "-";
    const us = ts.waitMicros() catch return "-";
    return std.fmt.bufPrint(buf, "{d}", .{us / 1000}) catch "-";
}

noinline fn showThreads(row: *const abi.ProcessInfo, timing: bool) !bool {
    var records: [abi.thread_capacity]abi.ThreadInfo = undefined;
    const n = cater.native.threads(row.pid, &records);
    if (n == cater.abi.posix.negErrno(.ESRCH)) return false;
    if (n < 0) return error.Lookup;
    var name: [32]u8 = undefined;
    for (records[0..@intCast(n)]) |task| {
        var buf: [40]u8 = undefined;
        const cpu = if (timing) try std.fmt.bufPrint(&buf, "{d:>10} ", .{(task.user_us +| task.system_us) / 1000}) else "";
        io.print("{d:>5} {d:>5} {d:>3} {x:>16} {d:>6} {s:<5}{s} {d:>3} {s:<10} {s}{s}\n", .{
            task.pid, task.tid, task.cpu, task.allowed, task.migrations, scheduling.name(task.policy), if (task.reset_on_fork != 0) "*" else " ", task.nice, @tagName(task.state), cpu, row.displayName(&name),
        });
    }
    return n != 0;
}

fn list(argv: []const [:0]const u8) !u8 {
    var timing = false;
    var memory = false;
    var tasks = false;
    var args = argv[1..];
    while (args.len != 0) : (args = args[1..]) {
        if (!timing and std.mem.eql(u8, args[0], "-t")) {
            timing = true;
        } else if (!memory and !tasks and std.mem.eql(u8, args[0], "-L")) {
            tasks = true;
        } else if (!memory and !tasks and std.mem.eql(u8, args[0], "-m")) {
            memory = true;
        } else break;
    }
    var filter: Filter = .all;
    var id: u32 = 0;
    if (args.len == 2) {
        filter = if (std.mem.eql(u8, args[0], "-p")) .pid else if (std.mem.eql(u8, args[0], "-g")) .group else if (std.mem.eql(u8, args[0], "-s")) .session else return error.Usage;
        id = try std.fmt.parseInt(u31, args[1], 10);
        if (id == 0) {
            const current = switch (filter) {
                .pid => api.getpid(),
                .group => api.getpgid(0),
                .session => api.getsid(0),
                .all => unreachable,
            };
            if (current < 0) return error.Lookup;
            id = @intCast(current);
        }
    } else if (args.len != 0) return error.Usage;

    var records: [abi.process_capacity]abi.ProcessInfo = undefined;
    const count = cater.native.processes(&records);
    if (count < 0) {
        io.eprint("ps: cannot read process list ({d})\n", .{count});
        return 1;
    }
    const rows = records[0..@intCast(count)];
    std.mem.sort(abi.ProcessInfo, rows, {}, byPid);
    const header = if (tasks) "  PID   TID CPU             MASK  MOVES POLICY  NI STATE      " else if (memory) "  PID   VSZ(KiB)   RSS(KiB)  DATA(KiB) STACK(KiB)  PEAK(KiB) " else "  PID  PPID  PGID   SID  THR STATE    ";
    io.print("{s}{s}COMMAND\n", .{ header, if (timing) "   CPU(ms) " else "" });
    var found = false;
    for (rows) |*row| {
        const value = switch (filter) {
            .all => id,
            .pid => row.pid,
            .group => row.pgid,
            .session => row.sid,
        };
        if (value != id) continue;
        if (tasks) {
            if (try showThreads(row, timing)) found = true;
            continue;
        }
        found = true;
        var name: [32]u8 = undefined;
        var ms: [32]u8 = undefined;
        var column: [40]u8 = undefined;
        const cpu = if (timing) try std.fmt.bufPrint(&column, "{s:>10} ", .{cpuTime(row.pid, &ms)}) else "";
        if (memory) {
            var info: abi.ProcessMemory = undefined;
            if (cater.native.processMemory(row.pid, &info) == 0) {
                io.print("{d:>5} {d:>10} {d:>10} {d:>10} {d:>10} {d:>10} {s}{s}\n", .{
                    row.pid, info.mapped / 1024, info.resident / 1024, info.data / 1024, info.stack / 1024, info.peak_resident / 1024, cpu, row.displayName(&name),
                });
            } else {
                io.print("{d:>5}          -          -          -          -          - {s}{s}\n", .{ row.pid, cpu, row.displayName(&name) });
            }
            continue;
        }
        io.print("{d:>5} {d:>5} {d:>5} {d:>5} {d:>4} {s:<8} {s}{s}\n", .{
            row.pid, row.ppid, row.pgid, row.sid, row.threads, @tagName(row.state), cpu, row.displayName(&name),
        });
    }
    return if (found) 0 else 1;
}

/// Filter by process, group or session. Zero selects this program's ID.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage ++ "Use zero for the current process, group or session. Use -t for total CPU milliseconds.\nUse -L for thread IDs, CPU placement, affinity, moves, policy (* for reset), and nice values.\nUse -m for virtual, resident, private data, initial stack and peak resident KiB.\n");
        return 0;
    }
    return list(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
}
