//! Layer 3 system procfs records. Format immutable samples into caller-owned
//! buffers outside all kernel locks. Numeric fields never expose addresses.

const std = @import("std");
const monitor = @import("cater_abi").native.monitor;
const native = @import("cater_abi").native;
const ticks = @import("cater_abi").posix.usage.ticks;
const Writer = std.Io.Writer;
const System = monitor.System;
const Cpu = monitor.Cpu;

fn seconds(w: *Writer, us: u64) !void {
    try w.print("{d}.{d:0>2}", .{ us / 1_000_000, us / 10_000 % 100 });
}

/// Uptime is wall time. Idle time sums the idle intervals of every CPU.
pub fn uptime(w: *Writer, value: *const System) !void {
    try seconds(w, value.uptime_us);
    try w.writeByte(' ');
    try seconds(w, value.cpu.idle_us);
    try w.writeByte('\n');
}

/// Use the same 16-bit fractional loads as sysinfo, rounded for display.
pub fn loadavg(w: *Writer, value: *const System) !void {
    for (value.loads) |raw| {
        const scaled: u64 = @intCast((@as(u128, raw) * 100 + monitor.load_scale / 2) / monitor.load_scale);
        try w.print("{d}.{d:0>2} ", .{ scaled / 100, scaled % 100 });
    }
    try w.print("{d}/{d} {d}\n", .{ value.cpu.runnable, value.tasks, value.last_tid });
}

fn kib(w: *Writer, key: []const u8, bytes: u64) !void {
    try w.print("{s:<16}{d:>8} kB\n", .{ key, bytes / 1024 });
}

/// Only immediately free pages are guaranteed available. A live mapping
/// can still own every cached page. The kernel has no swap or buffer cache.
pub fn meminfo(w: *Writer, value: *const System) !void {
    try kib(w, "MemTotal:", value.total_bytes);
    try kib(w, "MemFree:", value.free_bytes);
    try kib(w, "MemAvailable:", value.free_bytes);
    try kib(w, "Buffers:", 0);
    try kib(w, "Cached:", value.cached_bytes);
    try kib(w, "SwapCached:", 0);
    try kib(w, "SwapTotal:", 0);
    try kib(w, "SwapFree:", 0);
    try kib(w, "Shmem:", 0);
    try kib(w, "Slab:", value.slab_bytes);
    try kib(w, "SReclaimable:", 0);
    try kib(w, "SUnreclaim:", value.slab_bytes);
}

fn cpuLine(w: *Writer, row: *const Cpu, aggregate: bool) !void {
    if (aggregate) try w.writeAll("cpu ") else try w.print("cpu{d}", .{row.id});
    try w.print(" {d} {d} {d} {d} 0 0 0 0 0 0\n", .{
        ticks(row.user_us), ticks(row.nice_us), ticks(row.system_us), ticks(row.idle_us),
    });
}

/// Preserve all ten Linux CPU columns. The existing real-time clock has
/// the same epoch as uptime and no separate I/O wait accounting.
pub fn stat(w: *Writer, value: *const System, cpus: []const Cpu, boot_seconds: u64) !void {
    const cpu = &value.cpu;
    try cpuLine(w, cpu, true);
    for (cpus) |*row| try cpuLine(w, row, false);
    try w.print("intr {d}\nctxt {d}\nbtime {d}\nprocesses {d}\n", .{
        cpu.ticks +| cpu.ipis +| cpu.external, cpu.switches, boot_seconds, value.created,
    });
    try w.print("procs_running {d}\nprocs_blocked 0\n", .{cpu.runnable});
}

/// All CPUs retain their logical IDs even when a secondary failed startup.
pub fn interrupts(w: *Writer, cpus: []const Cpu) !void {
    try w.writeAll("         ");
    for (cpus) |row| try w.print("      CPU{d:<3}", .{row.id});
    try w.writeByte('\n');
    inline for (.{ "TIMER", "IPI", "EXT" }, .{ "ticks", "ipis", "external" }) |label, field| {
        try w.print("{s:>8}:", .{label});
        for (cpus) |row| try w.print(" {d:>11}", .{@field(row, field)});
        try w.writeByte('\n');
    }
}

/// Leave room for every per-hart counter even when all have twenty digits.
pub fn interruptCapacity(cpu_count: usize) usize {
    return (4 + native.irq_capacity) * (96 + 22 * cpu_count);
}

/// One claimed source per row, even if several devices share the line.
pub fn interruptLine(w: *Writer, cpus: []const Cpu, route: native.IrqInfo) !void {
    try w.print("{d:>8}:", .{route.source});
    for (cpus) |cpu| try w.print(" {d:>11}", .{if (cpu.id == route.cpu) route.deliveries else @as(u64, 0)});
    try w.print("  {s}  ", .{if (route.isMessage()) @as([]const u8, "MSI-X") else route.kind.name()});
    try route.writeClients(w);
    try w.writeByte('\n');
}

/// Report discovered hardware IDs and the counter frequency. A timebase
/// is not a CPU frequency, and build flags do not describe the hardware ISA.
pub fn processor(w: *Writer, id: u32, hardware_id: u64, machine: []const u8, hz: u64) !void {
    try w.print("processor\t: {d}\nhardware id\t: {d}\nmachine\t\t: {s}\ntimebase\t: {d} Hz\n\n", .{
        id, hardware_id, machine, hz,
    });
}

test "uptime and load use distinct units with hundredth carry and summed idle" {
    const t = std.testing;
    var bytes: [256]u8 = undefined;
    var w = Writer.fixed(&bytes);
    const data = System{
        .uptime_us = 2_049_100,
        .cpu = .{ .idle_us = 4_900_000, .runnable = 2 },
        .loads = .{ 65535, 1 << 15, 3277 },
        .tasks = 8,
        .last_tid = 123,
    };
    try uptime(&w, &data);
    try loadavg(&w, &data);
    try t.expectEqualStrings("2.04 4.90\n1.00 0.50 0.05 2/8 123\n", w.buffered());
}

test "machine stat preserves sparse CPU identities, interrupt totals and clock ticks" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    const cpus = [_]Cpu{
        .{ .user_us = 9999, .nice_us = 20000, .ticks = 7, .switches = 2 },
        .{ .id = 6, .user_us = 1, .system_us = 30100, .idle_us = 40100, .ipis = 9, .external = 4 },
    };
    var sys = System{ .created = 6 };
    for (cpus) |row| sys.cpu.add(row);
    try stat(&w, &sys, &cpus, 1_700_000_000);
    try t.expectEqualStrings(
        "cpu  1 2 3 4 0 0 0 0 0 0\ncpu0 0 2 0 0 0 0 0 0 0 0\ncpu6 0 0 3 4 0 0 0 0 0 0\n" ++
            "intr 20\nctxt 2\nbtime 1700000000\nprocesses 6\nprocs_running 0\nprocs_blocked 0\n",
        w.buffered(),
    );
    w = .fixed(&buf);
    try interrupts(&w, &cpus);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "CPU6") != null);
    w = .fixed(buf[0..10]);
    try t.expectError(error.WriteFailed, stat(&w, &sys, &cpus, 1_700_000_000));
}

test "memory units are KiB and mapped pages are not free" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var w = Writer.fixed(&buf);
    try meminfo(&w, &.{ .total_bytes = 8192, .free_bytes = 1024, .cached_bytes = 4096, .slab_bytes = 2048 });
    var words = std.mem.tokenizeAny(u8, w.buffered(), " \n");
    for ([_]u64{ 8, 1, 1, 0, 4, 0, 0, 0, 0, 2, 0, 2 }) |want| {
        _ = words.next() orelse return error.MissingKey;
        try t.expectEqual(want, try std.fmt.parseInt(u64, words.next().?, 10));
        try t.expectEqualStrings("kB", words.next().?);
    }
    try t.expect(words.next() == null);
}

test "interrupt rows count a shared claim once on the specified CPU" {
    var buf: [interruptCapacity(2)]u8 = undefined;
    var w = Writer.fixed(&buf);
    const cpus = [_]Cpu{ .{ .id = 2 }, .{ .id = 6 } };
    const route: native.IrqInfo = .{ .deliveries = 89, .hart = 4, .cpu = 6, .source = 33, .context = 3, .wired_limit = 96, .message_limit = 255, .kind = .imsic, .owners = 14 };
    try interruptLine(&w, &cpus, route);
    try std.testing.expectEqualStrings("      33:           0          89  APLIC-IMSIC  virtio-rng,eth0,eth1\n", w.buffered());
    try std.testing.expectEqual(2, route.networkCount());
    try std.testing.expectEqual(3, route.clients());
}
