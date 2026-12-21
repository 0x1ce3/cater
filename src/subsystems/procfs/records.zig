//! Layer 3 procfs text records. Format only value snapshots after dropping
//! all kernel locks. Unmeasured counters stay zero and no pointers escape.

const std = @import("std");
const p = @import("../../abi/posix.zig");
const native = @import("../../abi/native.zig");
const Counters = @import("../../ke/sched/runtime.zig").Counters;
const Writer = std.Io.Writer;
const ticks = p.usage.ticks;
const page = @import("../../mm/addr.zig").page_size;

/// Linux states represented by the scheduler and process lifecycle.
pub const State = enum(u8) {
    running = 'R',
    sleeping = 'S',
    stopped = 'T',
    zombie = 'Z',
};

/// A process or thread at one observation. Times use microseconds internally.
pub const Sample = struct {
    pid: u32,
    tid: u32,
    ppid: u32 = 0,
    pgid: u32 = 0,
    sid: u32 = 0,
    tty: u32 = 0,
    foreground: i64 = -1,
    umask: u32 = 0,
    name: [16]u8 = @splat(0),
    state: State = .running,
    exit_code: i32 = 0,
    threads: usize = 1,
    fd_capacity: usize = 0,
    cpu: u32 = 0,
    allowed: u64 = 0,
    nice: i8 = 0,
    policy: u32 = 0,
    started_us: u64 = 0,
    own: Counters = .{},
    children: Counters = .{},
    memory: native.ProcessMemory = .{},
    pending: u64 = 0,
    shared: u64 = 0,
    blocked: u64 = 0,
    ignored: u64 = 0,
    caught: u64 = 0,

    /// Keep the Linux 15-byte comm prefix and sanitize record delimiters.
    pub fn setName(self: *Sample, bytes: []const u8) void {
        const n = @min(bytes.len, self.name.len - 1);
        for (bytes[0..n], 0..) |c, i| self.name[i] = if (c < 32 or c == 127) '?' else c;
        self.name[n] = 0;
    }

    /// Return the bounded command name without the terminating NUL.
    pub fn comm(self: *const Sample) []const u8 {
        return std.mem.sliceTo(&self.name, 0);
    }

    /// Linux stat uses USER_HZ for times, bytes for vsize and pages for RSS.
    pub fn stat(self: *const Sample, w: *Writer) !void {
        try w.print("{d} ({s}) {c} {d} {d} {d}", .{ self.tid, self.comm(), @backingInt(self.state), self.ppid, self.pgid, self.sid });
        try w.print(" {d} {d} 0", .{ self.tty, self.foreground });
        try w.print(" {d} {d} {d} {d}", .{ self.own.minor_faults, self.children.minor_faults, self.own.major_faults, self.children.major_faults });
        try w.print(" {d} {d} {d} {d}", .{ ticks(self.own.user_us), ticks(self.own.system_us), ticks(self.children.user_us), ticks(self.children.system_us) });
        try w.print(" {d} {d} {d} 0", .{ 20 + self.nice, self.nice, self.threads });
        try w.print(" {d} {d} {d} {d}", .{ ticks(self.started_us), self.memory.mapped, self.memory.resident / page, p.RLIM_INFINITY });
        // Fields 26–30 and 35–37 have no exported addresses or swap counts.
        try w.print(" 0 0 0 0 0 {d} {d} {d} {d} 0 0 0", .{
            self.pending & 0x7fff_ffff, self.blocked & 0x7fff_ffff, self.ignored & 0x7fff_ffff, self.caught & 0x7fff_ffff,
        });
        const exit_signal: u32 = if (self.tid == self.pid) p.SIGCHLD else 0;
        try w.print(" {d} {d} 0 {d}", .{ exit_signal, self.cpu, self.policy });
        // 42–51 are block delay, guest times and process image addresses.
        try w.print(" 0 0 0 0 0 0 0 0 0 0 {d}\n", .{self.exit_code});
    }

    /// Seven page counts. The VM does not split out text or shared RSS.
    pub fn statm(self: *const Sample, w: *Writer) !void {
        const mem = self.memory;
        try w.print("{d} {d} 0 0 0 {d} 0\n", .{ mem.mapped / page, mem.resident / page, (mem.data +| mem.stack) / page });
    }

    /// Named process fields for line-oriented tools.
    pub fn status(self: *const Sample, w: *Writer) !void {
        try w.print("Name:\t{s}\nUmask:\t{o:0>4}\nState:\t{c} ({s})\n", .{ self.comm(), self.umask, @backingInt(self.state), @tagName(self.state) });
        try w.print("Tgid:\t{d}\nPid:\t{d}\nPPid:\t{d}\nTracerPid:\t0\n", .{ self.pid, self.tid, self.ppid });
        try w.writeAll("Uid:\t0\t0\t0\t0\nGid:\t0\t0\t0\t0\n");
        try w.print("FDSize:\t{d}\nNStgid:\t{d}\nNSpid:\t{d}\nNSpgid:\t{d}\nNSsid:\t{d}\n", .{ self.fd_capacity, self.pid, self.tid, self.pgid, self.sid });
        const mem = self.memory;
        try w.print("VmSize:\t{d} kB\nVmHWM:\t{d} kB\nVmRSS:\t{d} kB\n", .{ mem.mapped / 1024, mem.peak_resident / 1024, mem.resident / 1024 });
        try w.print("VmData:\t{d} kB\nVmStk:\t{d} kB\nThreads:\t{d}\n", .{ mem.data / 1024, mem.stack / 1024, self.threads });
        try w.print("SigPnd:\t{x:0>16}\nShdPnd:\t{x:0>16}\nSigBlk:\t{x:0>16}\n", .{ self.pending, self.shared, self.blocked });
        try w.print("SigIgn:\t{x:0>16}\nSigCgt:\t{x:0>16}\n", .{ self.ignored, self.caught });
        try w.writeAll("Cpus_allowed:\t");
        if (self.allowed >> 32 != 0) try w.print("{x:0>8},", .{self.allowed >> 32});
        try w.print("{x:0>8}\nCpus_allowed_list:\t", .{self.allowed & 0xffff_ffff});
        try writeCpuList(w, self.allowed);
        try w.print("\nvoluntary_ctxt_switches:\t{d}\nnonvoluntary_ctxt_switches:\t{d}\n", .{ self.own.voluntary, self.own.involuntary });
    }
};

fn writeCpuList(w: *Writer, mask: u64) !void {
    var remaining = mask;
    while (remaining != 0) {
        const first: u7 = @ctz(remaining);
        const width: u7 = @ctz(~(remaining >> @intCast(first)));
        const end = first + width;
        try w.print("{d}", .{first});
        if (width > 1) try w.print("-{d}", .{end - 1});
        if (end == 64) return;
        remaining &= @as(u64, std.math.maxInt(u64)) << @as(u6, @intCast(end));
        if (remaining != 0) try w.writeByte(',');
    }
}

/// Supported resource limits in the order used by Linux procfs.
pub const Limits = struct {
    cpu: p.Rlimit,
    fsize: p.Rlimit,
    data: p.Rlimit,
    stack: p.Rlimit,
    tasks: p.Rlimit,
    nofile: p.Rlimit,
    mapped: p.Rlimit,
    pending: p.Rlimit,
    nice: p.Rlimit,

    fn field(w: *Writer, value: u64) !void {
        if (value == p.RLIM_INFINITY) return w.writeAll("unlimited            ");
        try w.print("{d:<21}", .{value});
    }

    fn row(w: *Writer, name: []const u8, value: p.Rlimit, units: []const u8) !void {
        try w.print("{s:<26}", .{name});
        try field(w, value.rlim_cur);
        try field(w, value.rlim_max);
        try w.print("{s}\n", .{units});
    }

    /// Print only limit pairs implemented by the process manager.
    pub fn write(self: *const Limits, w: *Writer) !void {
        try w.writeAll("Limit                     Soft Limit           Hard Limit           Units\n");
        try row(w, "Max cpu time", self.cpu, "seconds");
        try row(w, "Max file size", self.fsize, "bytes");
        try row(w, "Max data size", self.data, "bytes");
        try row(w, "Max stack size", self.stack, "bytes");
        try row(w, "Max processes", self.tasks, "processes");
        try row(w, "Max open files", self.nofile, "files");
        try row(w, "Max address space", self.mapped, "bytes");
        try row(w, "Max pending signals", self.pending, "signals");
        try row(w, "Max nice priority", self.nice, "");
    }
};

test "proc stat field positions, page counts and tick conversions" {
    const t = std.testing;
    var s = Sample{
        .pid = 8,
        .tid = 8,
        .ppid = 1,
        .pgid = 5,
        .sid = 2,
        .threads = 3,
        .state = .sleeping,
        .cpu = 2,
        .nice = 5,
        .policy = 3,
        .started_us = 1_200_000,
        .own = .{ .user_us = 20_005, .system_us = 89_999 },
        .memory = .{ .mapped = 16384, .resident = 8192, .data = 4096, .stack = 8192 },
    };
    s.setName("one two)three\nfour");
    var data: [1024]u8 = undefined;
    var w: Writer = .fixed(&data);
    try s.stat(&w);
    try t.expect(std.mem.startsWith(u8, w.buffered(), "8 (one two)three?f) S 1 5 2 0 -1 0 "));
    const after = std.mem.lastIndexOfScalar(u8, w.buffered(), ')').? + 1;
    var it = std.mem.tokenizeAny(u8, w.buffered()[after..], " \n");
    var fields: [53][]const u8 = undefined;
    for (fields[3..]) |*part| part.* = it.next() orelse return error.ShortRecord;
    try t.expect(it.next() == null);
    for ([_]usize{ 14, 15, 18, 19, 20, 22, 23, 24, 38, 39, 41, 52 }, [_][]const u8{ "2", "8", "25", "5", "3", "120", "16384", "2", "17", "2", "3", "0" }) |i, value|
        try t.expectEqualStrings(value, fields[i]);
    w = .fixed(&data);
    try s.statm(&w);
    try t.expectEqualStrings("4 2 0 0 0 3 0\n", w.buffered());
}

test "proc status CPU ranges include bit 63 and reject short writes" {
    const t = std.testing;
    var storage: [2048]u8 = undefined;
    var w: Writer = .fixed(&storage);
    var s = Sample{ .pid = 9, .tid = 13, .allowed = 0x8000_0000_0000_001d, .umask = 0o22 };
    s.setName("worker");
    try s.status(&w);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "Umask:\t0022\n") != null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "Cpus_allowed:\t80000000,0000001d\nCpus_allowed_list:\t0,2-4,63\n") != null);
    w = .fixed(&storage);
    try writeCpuList(&w, std.math.maxInt(u64));
    try t.expectEqualStrings("0-63", w.buffered());
    w = .fixed(storage[0..8]);
    try t.expectError(error.WriteFailed, s.status(&w));
}
