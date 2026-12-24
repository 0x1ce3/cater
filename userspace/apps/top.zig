//! Userspace process monitor. Match samples by PID and logical CPU ID.
//! Keep canonical input and normal signal handling so stop, resume and
//! interruption never strand a shell with changed terminal modes.

const std = @import("std");
const cater = @import("cater");
const api = cater.posix;
const abi = cater.abi.native;
const p = cater.abi.posix;
const monitor = cater.monitor;
const out = @import("monitor_output.zig");
const args = @import("monitor_args.zig");

const usage = "usage: top [-b1m] [-n count] [-d delay] [-p pid] [-l rows]\n" ++
    "Use -b for batch, -1 for per-CPU rows, -m to sort by RSS and -p 0 for self.\n" ++
    "Delay accepts seconds or ms. Type q then Enter to quit a live view.\n";

const Row = struct {
    process: abi.ProcessInfo,
    rss: ?u64,
    micros: ?u64,
    usage_tenths: ?u64,

    fn before(memory: bool, a: Row, b: Row) bool {
        const left = if (memory) a.rss else a.usage_tenths;
        const right = if (memory) b.rss else b.usage_tenths;
        if (left != right) {
            if (left == null) return false;
            if (right == null) return true;
            return left.? > right.?;
        }
        return a.process.pid < b.process.pid;
    }

    fn display(self: *const Row, width: usize) !void {
        var cpu: [32]u8 = undefined;
        var rss: [32]u8 = undefined;
        var clock: [32]u8 = undefined;
        var name: [32]u8 = undefined;
        const pc = if (self.usage_tenths) |v| try std.fmt.bufPrint(&cpu, "{d}.{d}", .{ v / 10, v % 10 }) else "-";
        const resident = if (self.rss) |v| try std.fmt.bufPrint(&rss, "{d}", .{v / 1024}) else "-";
        const ms = if (self.micros) |v| try std.fmt.bufPrint(&clock, "{d}", .{v / 1000}) else "-";
        const state = switch (self.process.state) {
            .running => "live",
            .stopped => "stopped",
            .zombie => "zombie",
        };
        const label = self.process.displayName(&name);
        try out.print("{d:>5} {d:>4} {s:<7} {s:>9} {s:>7} {s:>10} {s}\n", .{
            self.process.pid, self.process.threads, state, resident, pc, ms, label[0..@min(label.len, width)],
        });
    }
};

const Frame = struct {
    system: monitor.Snapshot = .{},
    rows: [abi.process_capacity]Row = undefined,
    count: usize = 0,

    fn previous(self: *const Frame, pid: u32) ?u64 {
        for (self.rows[0..self.count]) |*row| {
            if (row.process.pid == pid) return row.micros;
        }
        return null;
    }

    fn read(self: *Frame, cfg: args.Options, prior: ?*const Frame) !void {
        var processes: [abi.process_capacity]abi.ProcessInfo = undefined;
        const n = cater.native.processes(&processes);
        if (n < 0) return error.ProcessQueryFailed;
        self.count = 0;
        try self.system.read();
        for (processes[0..@intCast(n)]) |process| {
            if (cfg.pid != null and cfg.pid.? != process.pid) continue;
            const us = monitor.processMicros(process.pid);
            var mem: abi.ProcessMemory = undefined;
            const valid = cater.native.processMemory(process.pid, &mem) == 0;
            // Retirement can invalidate both independent queries. Do not
            // display the last process's memory or invent a first interval.
            if (!valid and us == null and process.state != .zombie) continue;
            var rate: ?u64 = null;
            if (prior) |old| {
                const elapsed = self.system.info.uptime_us -| old.system.info.uptime_us;
                const start = old.previous(process.pid);
                if (start != null and us != null and us.? >= start.? and elapsed > 0)
                    rate = args.percent(us.? - start.?, elapsed);
            }
            self.rows[self.count] = .{
                .process = process,
                .rss = if (valid) mem.resident else null,
                .micros = us,
                .usage_tenths = rate,
            };
            self.count += 1;
        }
        if (cfg.pid != null and self.count == 0) return error.NoSuchProcess;
        std.sort.insertion(Row, self.rows[0..self.count], cfg.memory, Row.before);
    }

    fn show(self: *const Frame, prior: *const Frame, cfg: args.Options, live: bool) !void {
        const sys = &self.system.info;
        var limit: usize = cfg.limit orelse abi.process_capacity;
        var width: usize = 32;
        if (live) {
            var win: p.Winsize = undefined;
            if (api.windowSize(1, &win) == 0) {
                const used: usize = 6 + @as(usize, if (cfg.cores) sys.online else 0);
                if (win.rows > 0) limit = @min(limit, @max(1, win.rows -| used));
                if (win.cols > 0) width = @min(width, @max(1, win.cols -| 49));
            }
            try out.print("\x1b[H\x1b[2J", .{});
        }
        try out.uptime(sys, false);
        try out.cpuLine(sys.cpu.delta(prior.system.info.cpu), true);
        if (cfg.cores) {
            for (self.system.cpus()) |row| {
                const old = prior.system.find(row.id) orelse continue;
                try out.cpuLine(row.delta(old), false);
            }
        }
        try out.print("KiB   {d} total   {d} free   {d} cached   {d} slab\n", .{
            sys.total_bytes / 1024, sys.free_bytes / 1024, sys.cached_bytes / 1024, sys.slab_bytes / 1024,
        });
        try out.print("  PID  THR STATE     RSS(KiB)    CPU%    CPU(ms) COMMAND\n", .{});
        for (self.rows[0..@min(self.count, limit)]) |*row| try row.display(width);
        if (live) try out.print("Enter a command    q quit    m memory    p CPU    1 cores\n", .{});
    }
};

fn interactive() bool {
    var tty: p.tty.Termios = undefined;
    if (api.tcgetattr(0, &tty) != 0 or api.tcgetattr(1, &tty) != 0) return false;
    return api.tcgetpgrp(0) == api.getpgid(0);
}

fn wait(cfg: *args.Options, live: bool, ms: u32) !bool {
    if (!live) {
        try out.pause(ms);
        return true;
    }
    var fds = [_]p.PollFd{.{ .fd = 0, .events = p.POLLIN }};
    const rc = api.poll(&fds, @intCast(ms));
    if (rc == p.negErrno(.EINTR) or rc == 0) return true;
    if (rc < 0) return error.PollFailed;
    if (fds[0].revents & p.POLLIN == 0) return false;
    var line: [128]u8 = undefined;
    const n = api.read(0, &line);
    if (n <= 0) return false;
    for (line[0..@intCast(n)]) |ch| switch (ch) {
        'q', 'Q' => return false,
        '1' => cfg.cores = !cfg.cores,
        'm', 'M' => cfg.memory = true,
        'p', 'P' => cfg.memory = false,
        else => {},
    };
    return true;
}

fn run(cfg: *args.Options) !void {
    if (cfg.pid == 0) cfg.pid = @intCast(api.getpid());
    const live = !cfg.batch and interactive();
    var left: ?u32 = cfg.count;
    if (!live and left == null) left = 1;
    var first: Frame = .{};
    var second: Frame = .{};
    var last = &first;
    var next = &second;
    try last.read(cfg.*, null);
    var delay: u32 = @min(cfg.delay_ms, 200);
    while (try wait(cfg, live, delay)) {
        try next.read(cfg.*, last);
        try next.show(last, cfg.*, live);
        if (left) |*remaining| {
            remaining.* -= 1;
            if (remaining.* == 0) return;
        }
        if (!live) try out.print("\n", .{});
        std.mem.swap(*Frame, &last, &next);
        delay = cfg.delay_ms;
    }
}

/// Run a live foreground view or a finite report when redirected.
pub fn main(argv: []const [:0]const u8) u8 {
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--help")) {
        cater.io.writeAll(1, usage);
        return 0;
    }
    var cfg = args.parse(argv) catch {
        cater.io.writeAll(2, usage);
        return 2;
    };
    run(&cfg) catch |err| return out.failed("top", err);
    return 0;
}
