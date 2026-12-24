//! Layer 1 console logger and bounded diagnostic history.
//!
//! Formats leveled, subsystem-tagged log lines (`[INFO ][cpu0][boot] ...`) to
//! both the active Serial sink (early console -> FDT-discovered MMIO UART) and
//! the Flanterm graphical framebuffer console. Protected by a rank-7 IRQ spinlock
//! that is bypassed in emergency panic mode so crash diagnostics never deadlock.

const std = @import("std");
const spinlock = @import("../sync/spinlock.zig");
const history = @import("log_history.zig");
const k = @import("cater_abi").kmsg;

/// Log severity levels ordered from most verbose to most critical.
pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,
    fatal = 4,

    fn tag(self: Level) []const u8 {
        return switch (self) {
            .debug => "DEBUG",
            .info => "INFO ",
            .warn => "WARN ",
            .err => "ERROR",
            .fatal => "FATAL",
        };
    }

    fn ansiColor(self: Level) []const u8 {
        return switch (self) {
            .debug => "\x1b[36m", // Cyan
            .info => "\x1b[32m", // Green
            .warn => "\x1b[33m", // Yellow
            .err => "\x1b[31m", // Red
            .fatal => "\x1b[1;31m", // Bold Red
        };
    }
};

/// Kernel subsystem tags for structured log filtering.
pub const Scope = enum {
    boot,
    hal,
    fdt,
    irq,
    mm,
    smp,
    sched,
    ob,
    ipc,
    block,
    entropy,
    pci,
    net,
    vfs,
    proc,
    syscall,
    ktest,
    panic,
};

/// Function pointer type for writing a single byte to the active serial sink.
pub const SerialWriteByteFn = *const fn (u8) void;

/// Function pointer type for querying the current logical CPU ID.
pub const CpuIdFn = *const fn () u32;

/// Function pointer type for querying monotonic uptime in microseconds.
pub const UptimeUsFn = *const fn () u64;

var serial_writer: ?SerialWriteByteFn = null;
var cpu_id_fn: ?CpuIdFn = null;
var uptime_us_fn: ?UptimeUsFn = null;
const Sink = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, []const u8) void,
};

var fb_sink: ?Sink = null;
var min_level: Level = .debug;
const slots = 256;
var ring: history.History(slots) = .{};
var changed = std.atomic.Value(bool).init(false);

/// Upper bound for a complete classic snapshot.
pub const capacity = slots * k.record_limit;

// A timer must not switch from the idle thread to a console writer while
// the idle thread owns the sink. The writer could spin forever on this CPU.
var log_lock = spinlock.IrqSpinLock.init(.console_log);
/// Set during kernel panic to bypass `log_lock` and guarantee crash output.
var panic_bypass: std.atomic.Value(bool) = .init(false);

/// Registers the low-level serial output sink (upgradable from early console to MMIO UART).
pub fn setSerialSink(writer_fn: SerialWriteByteFn) void {
    serial_writer = writer_fn;
}

/// Registers the Per-CPU logical ID provider once SMP Per-CPU storage is online.
pub fn setCpuIdProvider(provider: CpuIdFn) void {
    cpu_id_fn = provider;
}

/// Registers the monotonic microsecond clock provider once timers are calibrated.
pub fn setUptimeProvider(provider: UptimeUsFn) void {
    uptime_us_fn = provider;
}

/// Bind a boot-lifetime console before bringing up other CPUs. The
/// caller owns the device and the logger serializes subsequent writes.
pub fn setFramebufferSink(context: *anyopaque, write: *const fn (*anyopaque, []const u8) void) void {
    fb_sink = .{ .context = context, .write = write };
}

/// Enables lock-free emergency output mode during fatal kernel panics.
pub fn enterEmergencyMode() void {
    panic_bypass.store(true, .seq_cst);
}

/// Writes raw bytes directly to all active sinks without formatting headers.
/// Intended for panic stack traces and diagnostic banners.
pub fn writeRaw(bytes: []const u8) void {
    const guard = acquireLogLock();
    defer if (guard) |g| log_lock.unlock(g);
    writeSinksLocked(bytes);
}

/// Writes userspace `/dev/console` output to both serial (expanding `\n` -> `\r\n`) and Flanterm.
pub fn writeUserConsole(bytes: []const u8) void {
    const guard = acquireLogLock();
    defer if (guard) |g| log_lock.unlock(g);
    for (bytes) |b| {
        if (b == '\n') {
            writeSinksLocked("\r\n");
        } else {
            writeSinksLocked(&.{b});
        }
    }
}

/// Formats raw text without a structured prefix directly to all active sinks.
pub fn printRaw(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.print(fmt, args) catch {};
    writeRaw(w.buffered());
}

/// Logs a formatted line at `Level.debug`.
pub fn debug(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    logMessage(.debug, scope, fmt, args);
}

/// Logs a formatted line at `Level.info`.
pub fn info(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    logMessage(.info, scope, fmt, args);
}

/// Logs a formatted line at `Level.warn`.
pub fn warn(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    logMessage(.warn, scope, fmt, args);
}

/// Logs a formatted line at `Level.err`.
pub fn err(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    logMessage(.err, scope, fmt, args);
}

/// Logs a formatted line at `Level.fatal`.
pub fn fatal(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    logMessage(.fatal, scope, fmt, args);
}

fn logMessage(level: Level, scope: Scope, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(level) < @backingInt(min_level)) return;

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    const us: u64 = if (uptime_us_fn) |f| f() else 0;
    const secs = us / 1_000_000;
    const frac = us % 1_000_000;
    const cpu_id: u32 = if (cpu_id_fn) |f| f() else 0;

    w.print(
        "[{d:>4}.{d:0>6}] {s}[{s}]\x1b[0m [cpu{d}] [{s}] ",
        .{ secs, frac, level.ansiColor(), level.tag(), cpu_id, @tagName(scope) },
    ) catch {};
    const begin = w.buffered().len;
    w.print(fmt, args) catch {};
    const body = w.buffered()[begin..];
    w.writeAll("\r\n") catch {};

    // Preserve raw panic output even if a different hart owns the ring.
    if (panic_bypass.load(.acquire)) return writeSinksLocked(w.buffered());
    publishKernel(level, cpu_id, scope, us, body, w.buffered());
}

fn acquireLogLock() ?spinlock.IrqGuard {
    if (panic_bypass.load(.acquire)) return null;
    return log_lock.lock();
}

fn writeSinksLocked(bytes: []const u8) void {
    if (serial_writer) |put| {
        for (bytes) |b| {
            put(b);
        }
    }
    if (fb_sink) |sink| sink.write(sink.context, bytes);
}

// Format and escape before acquiring the leaf lock. Loggers can run
// while holding any lower-ranked lock, including a scheduler queue.
noinline fn publishKernel(level: Level, cpu: u32, scope: Scope, stamp: u64, text: []const u8, line: []const u8) void {
    const priority: u16 = switch (level) {
        .debug => 7,
        .info => 6,
        .warn => 4,
        .err => 3,
        .fatal => 0,
    };
    var bytes: [k.text_limit]u8 = undefined;
    const prefix = std.fmt.bufPrint(&bytes, "[cpu{d}] [{s}] ", .{ cpu, @tagName(scope) }) catch unreachable;
    const rest = bytes[prefix.len..];
    const used = history.encode(rest, text, true) catch blk: {
        const marker = "[message too long]";
        @memcpy(rest[0..marker.len], marker);
        break :blk marker.len;
    };
    const guard = acquireLogLock() orelse return writeSinksLocked(line);
    defer log_lock.unlock(guard);
    ring.push(priority, stamp, bytes[0 .. prefix.len + used]);
    changed.store(true, .release);
    if (priority < ring.level) writeSinksLocked(line);
}

/// The timer drains this flag outside the log lock. A producer never
/// takes the rank-4 wait list lock from a kernel logging path.
pub fn takeChange() bool {
    if (!changed.load(.acquire)) return false;
    return changed.swap(false, .acq_rel);
}

/// Append one already copied userspace message. Never pass its bytes to
/// a console or accept a kernel facility on behalf of an application.
pub fn submit(bytes: []const u8) error{InvalidArgument}!void {
    if (bytes.len > k.text_limit) return error.InvalidArgument;
    const parsed = k.userMessage(bytes);
    var escaped: [k.text_limit]u8 = undefined;
    const n = history.encode(&escaped, parsed.text, false) catch return error.InvalidArgument;
    const stamp = if (uptime_us_fn) |f| f() else 0;
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    ring.push(parsed.priority, stamp, escaped[0..n]);
}

/// Snapshot sequence boundaries and unread legacy byte count.
pub fn stats() history.Stats {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    return ring.stats();
}

/// Select a prefix-free tail window with complete records only.
pub fn select(limit: usize) history.Window {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    return ring.window(limit);
}

/// Clear through the sampled end, never through a later writer.
pub fn clear(end: u64) void {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    ring.clear(end);
}

/// Render a single record to kernel-owned temporary storage.
pub fn copyRecord(seq: u64, extended: bool, buf: *[k.record_limit]u8) error{Overrun}!?usize {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    return ring.copy(seq, extended, buf);
}

/// Sample the shared reader and copy its record under one lock.
pub fn peek(cursor: *history.Cursor, buf: *[k.record_limit]u8) ?usize {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    cursor.* = ring.reader;
    return ring.copy(cursor.seq, false, buf) catch unreachable;
}

/// Commit shared bytes after a successful transfer to the reader.
pub fn consume(cursor: history.Cursor, n: usize) void {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    ring.consume(cursor, n);
}

/// Change the threshold of structured kernel console messages.
pub fn console(action: k.Action, value: u32) error{InvalidArgument}!void {
    const guard = log_lock.lock();
    defer log_lock.unlock(guard);
    return ring.console(action, value);
}
