//! Layer 3 serial console transport. The lifecycle lock only protects
//! terminal state. The diagnostic sink runs after the lock is released.

const p = @import("cater_abi").posix;
const io_wait = @import("../core/sched/io_wait.zig");
const log = @import("../core/diagnostics/log.zig");
const lock = @import("../process/process.zig").lifecycleLock;
const Terminal = @import("terminal.zig").Terminal;

var serial: Terminal = .{};

/// The physical console has static lifetime across controlling sessions.
pub fn device() *Terminal {
    return &serial;
}

fn output(bytes: []const u8, expand: bool) void {
    if (expand) log.writeUserConsole(bytes) else log.writeRaw(bytes);
}

/// Route serial input from the UART interrupt to the current foreground job.
pub fn receive(byte: u8) void {
    const guard = lock().lock();
    const effect = serial.receiveLocked(byte);
    const expand = serial.mode.expandNewline();
    const readable = serial.input.readable(&serial.mode);
    lock().unlock(guard);

    var scratch: [96]u8 = undefined;
    const echo = effect.render(&scratch);
    if (echo.len != 0) output(echo, expand);
    if (effect.wake or effect.signal != 0)
        io_wait.notifyEvents(&serial.input, if (effect.wake and readable) p.POLLIN else 0);
}

/// Serial writes drain synchronously outside the terminal lock.
pub fn write(bytes: []const u8) error{ Interrupted, IoError }!usize {
    const expand = blk: {
        const guard = lock().lock();
        defer lock().unlock(guard);
        break :blk try serial.writeModeLocked();
    };
    output(bytes, expand);
    return bytes.len;
}
