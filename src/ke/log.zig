//! Structured dual-sink kernel logger.
//!
//! Formats leveled, subsystem-tagged log lines (`[INFO ][cpu0][boot] ...`) to
//! both the active Serial sink (early console -> FDT-discovered MMIO UART) and
//! the Flanterm graphical framebuffer console. Protected by a leaf atomic lock
//! that is bypassed in emergency panic mode so crash diagnostics never deadlock.

const std = @import("std");
const fb_console = @import("../drivers/video/fb_console.zig");
const boot_info = @import("../boot/boot_info.zig");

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
var fb_sink: fb_console.FbConsole = .{};
var min_level: Level = .debug;

/// Leaf spinlock protecting log line serialization across SMP CPUs.
var log_lock: std.atomic.Value(bool) = .init(false);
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

/// Initializes the graphical Flanterm framebuffer sink from `BootInfo`, if available.
pub fn initFramebuffer(fb: boot_info.FramebufferInfo) bool {
    fb_sink = fb_console.FbConsole.init(fb);
    return fb_sink.isActive();
}

/// Enables lock-free emergency output mode during fatal kernel panics.
pub fn enterEmergencyMode() void {
    panic_bypass.store(true, .seq_cst);
}

/// Writes raw bytes directly to all active sinks without formatting headers.
/// Intended for panic stack traces and diagnostic banners.
pub fn writeRaw(bytes: []const u8) void {
    const acquired = acquireLogLock();
    defer if (acquired) releaseLogLock();
    writeSinksLocked(bytes);
}

/// Writes userspace `/dev/console` output to both serial (expanding `\n` -> `\r\n`) and Flanterm.
pub fn writeUserConsole(bytes: []const u8) void {
    const acquired = acquireLogLock();
    defer if (acquired) releaseLogLock();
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
    w.print(fmt, args) catch {};
    w.writeAll("\r\n") catch {};

    const acquired = acquireLogLock();
    defer if (acquired) releaseLogLock();
    writeSinksLocked(w.buffered());
}

fn acquireLogLock() bool {
    if (panic_bypass.load(.acquire)) return false;
    while (log_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        if (panic_bypass.load(.acquire)) return false;
        std.atomic.spinLoopHint();
    }
    return true;
}

fn releaseLogLock() void {
    log_lock.store(false, .release);
}

fn writeSinksLocked(bytes: []const u8) void {
    if (serial_writer) |put| {
        for (bytes) |b| {
            put(b);
        }
    }
    fb_sink.write(bytes);
}
