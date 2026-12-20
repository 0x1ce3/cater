//! Userspace process viewer. Capture one bounded snapshot before sorting
//! and formatting, so a group change cannot mix rows from two scans.

const std = @import("std");
const cater = @import("cater");
const abi = cater.abi.native;
const api = cater.posix;
const io = cater.io;

const usage = "usage: ps [-p pid | -g pgid | -s sid]\n";
const Filter = enum { all, pid, group, session };

fn byPid(_: void, left: abi.ProcessInfo, right: abi.ProcessInfo) bool {
    return left.pid < right.pid;
}

fn list(args: []const [:0]const u8) !u8 {
    var filter: Filter = .all;
    var id: u32 = 0;
    if (args.len == 3) {
        filter = if (std.mem.eql(u8, args[1], "-p")) .pid else if (std.mem.eql(u8, args[1], "-g")) .group else if (std.mem.eql(u8, args[1], "-s")) .session else return error.Usage;
        id = try std.fmt.parseInt(u31, args[2], 10);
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
    } else if (args.len != 1) return error.Usage;

    var records: [abi.process_capacity]abi.ProcessInfo = undefined;
    const count = cater.native.processes(&records);
    if (count < 0) {
        io.eprint("ps: cannot read process list ({d})\n", .{count});
        return 1;
    }
    const rows = records[0..@intCast(count)];
    std.mem.sort(abi.ProcessInfo, rows, {}, byPid);
    io.writeAll(1, "  PID  PPID  PGID   SID  THR STATE    COMMAND\n");
    var found = false;
    for (rows) |*row| {
        const value = switch (filter) {
            .all => id,
            .pid => row.pid,
            .group => row.pgid,
            .session => row.sid,
        };
        if (value != id) continue;
        found = true;
        var name: [32]u8 = undefined;
        io.print("{d:>5} {d:>5} {d:>5} {d:>5} {d:>4} {s:<8} {s}\n", .{
            row.pid, row.ppid, row.pgid, row.sid, row.threads, @tagName(row.state), row.displayName(&name),
        });
    }
    return if (found) 0 else 1;
}

/// Filter by process, group or session. Zero selects this program's ID.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        io.writeAll(1, usage ++ "Use zero for the current process, group or session.\n");
        return 0;
    }
    return list(args) catch {
        io.writeAll(2, usage);
        return 2;
    };
}
