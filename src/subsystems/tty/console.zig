//! Layer 3 serial terminal. The process lifecycle lock owns the controlling
//! session, foreground group and bounded input state so group handoff and
//! input delivery cannot cross. Echo, blocking and usercopy run unlocked.

const std = @import("std");
const p = @import("../../abi/posix.zig");
const tty = p.tty;
const io_wait = @import("../../ke/sync/io_wait.zig");
const log = @import("../../ke/log.zig");
const time = @import("../../ke/time.zig");
const proc = @import("../proc/process.zig");
const Input = @import("line.zig").Input;
const Process = proc.Process;
const lock = proc.lifecycleLock;

const Terminal = struct {
    session: u32 = 0,
    foreground: u32 = 0,
    size: p.Winsize = .{ .rows = 24, .cols = 80 },
    modes: tty.Termios = .{},
    input: Input = .{},
    generation: u64 = 0,
};

var state: Terminal = .{};

fn associatedLocked(caller: *Process) bool {
    return caller.has_terminal and state.session == caller.membership.sid;
}

/// Bind the boot session to the primary console before the first enqueue.
pub fn initializeLocked(init: *Process) void {
    state.session = init.membership.sid;
    state.foreground = init.membership.pgid;
    init.has_terminal = true;
}

/// Only a session member retaining the controlling terminal can open /dev/tty.
pub fn associated(caller: *Process) bool {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return associatedLocked(caller);
}

/// Acquire an unowned console as a session leader. No cross-session steal.
pub fn acquire(caller: *Process) !void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (caller.pid != caller.membership.sid or (state.session != 0 and state.session != caller.pid))
        return error.GroupDenied;
    if (!associatedLocked(caller)) initializeLocked(caller);
}

fn releaseLocked() void {
    const fg = state.foreground;
    for (proc.tableLocked()) |entry| {
        const target = entry orelse continue;
        if (target.membership.sid == state.session) target.has_terminal = false;
    }
    state.session = 0;
    state.foreground = 0;
    state.input.flush();
    state.generation +%= 1;
    if (fg != 0) {
        proc.signal.groupLocked(fg, p.SIGHUP);
        proc.signal.groupLocked(fg, p.SIGCONT);
    }
    io_wait.notifyEvents(&state.input, 0);
}

/// Session leader exit releases the console for a future session.
pub fn exitedLocked(caller: *Process) void {
    if (caller.pid == state.session) releaseLocked();
}

/// A leader releases its whole session, other members drop only their link.
pub fn detach(caller: *Process) !void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (!associatedLocked(caller)) return error.NotTerminal;
    if (caller.pid == state.session) releaseLocked() else caller.has_terminal = false;
}

/// Query one ownership ID without exposing the process table.
pub fn owner(caller: *Process, session: bool) !u32 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (!associatedLocked(caller)) return error.NotTerminal;
    return if (session) state.session else state.foreground;
}

const AccessError = error{ Interrupted, IoError };

fn checkLocked(caller: *Process, sig: u32) AccessError!void {
    if (!associatedLocked(caller) or state.foreground == caller.membership.pgid) return;
    const ignored = caller.signals.ignores(sig);
    const masked = proc.currentTask().signals.mask & p.signalBit(sig) != 0;
    if (ignored or masked) {
        if (sig == p.SIGTTIN) return error.IoError;
        return;
    }
    if (proc.groups.orphanedLocked(caller.membership.pgid)) return error.IoError;
    proc.signal.groupLocked(caller.membership.pgid, sig);
    return error.Interrupted;
}

/// Give an existing job in the same session access to terminal input.
pub fn foreground(caller: *Process, pgid: i32) !void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (!associatedLocked(caller)) return error.NotTerminal;
    if (pgid < 0) return error.InvalidArgument;
    try checkLocked(caller, p.SIGTTOU);
    const group: u32 = @intCast(pgid);
    const sid = proc.groups.sessionLocked(group) orelse return error.NoProcess;
    if (sid != state.session) return error.GroupDenied;
    state.foreground = group;
    io_wait.notifyEvents(&state.input, 0);
}

/// Return the current window size. The serial link has no hardware query.
pub fn size() p.Winsize {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return state.size;
}

/// A resize signal belongs to the foreground job and only occurs on change.
pub fn resize(value: p.Winsize) void {
    const guard = lock().lock();
    defer lock().unlock(guard);
    if (std.meta.eql(state.size, value)) return;
    state.size = value;
    if (state.foreground != 0) proc.signal.groupLocked(state.foreground, p.SIGWINCH);
}

/// Read all current modes atomically.
pub fn modes() tty.Termios {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return state.modes;
}

/// Output drains synchronously. A flushing mode switch also discards input.
pub fn configure(caller: *Process, value: tty.Termios, discard: bool) !void {
    if (value.line != 0) return error.InvalidArgument;
    const guard = lock().lock();
    defer lock().unlock(guard);
    try checkLocked(caller, p.SIGTTOU);
    if (discard) {
        state.input.flush();
    } else if (state.modes.canonical() != value.canonical()) state.input.convert(value.canonical());
    state.modes = value;
    state.generation +%= 1;
    io_wait.notifyEvents(&state.input, if (state.input.readable(&state.modes)) p.POLLIN else 0);
}

/// Validate the queue selector before touching the input ring.
pub fn flush(caller: *Process, which: u64) !void {
    if (which > 2) return error.InvalidArgument;
    const guard = lock().lock();
    defer lock().unlock(guard);
    try checkLocked(caller, p.SIGTTOU);
    if (which != 1) {
        state.input.flush();
        state.generation +%= 1;
        io_wait.notifyEvents(&state.input, 0);
    }
}

/// Count readable bytes without consuming an EOF boundary.
pub fn available() i32 {
    const guard = lock().lock();
    defer lock().unlock(guard);
    return @intCast(state.input.available());
}

/// Recheck a blocked read if a thread or its parent changes job membership.
pub fn membershipChangedLocked() void {
    io_wait.notifyEvents(&state.input, 0);
}

fn output(bytes: []const u8, expand: bool) void {
    if (expand) log.writeUserConsole(bytes) else log.writeRaw(bytes);
}

/// Serial interrupt callback. Always route a signal to the group selected
/// at input time, even when none of its threads are reading the console.
pub fn receive(byte: u8) void {
    const guard = lock().lock();
    const effect = state.input.feed(&state.modes, byte);
    const expand = state.modes.expandNewline();
    const readable = state.input.readable(&state.modes);
    if (effect.signal != 0 and state.foreground != 0)
        proc.signal.groupLocked(state.foreground, effect.signal);
    lock().unlock(guard);

    if (effect.length != 0) output(effect.echo[0..effect.length], expand);
    // Long words can span the entire ring. Bound interrupt-time output
    // even when a single VWERASE discards thousands of input bytes.
    if (effect.erase > 32) {
        var buf: [32]u8 = undefined;
        const sequence = std.fmt.bufPrint(&buf, "\x1b[{d}D\x1b[K", .{effect.erase}) catch unreachable;
        log.writeRaw(sequence);
    } else if (effect.erase != 0) {
        const backspaces: [32][3]u8 = @splat(.{ 8, ' ', 8 });
        log.writeRaw(std.mem.asBytes(&backspaces)[0 .. effect.erase * 3]);
    }
    if (effect.wake or effect.signal != 0)
        io_wait.notifyEvents(&state.input, if (effect.wake and readable) p.POLLIN else 0);
}

/// Subscribe before reading mode-dependent readiness.
pub fn poll(waiter: ?*io_wait.Waiter) u16 {
    if (waiter) |w| w.watch(&state.input);
    const guard = lock().lock();
    defer lock().unlock(guard);
    return if (state.input.readable(&state.modes)) p.POLLIN | p.POLLOUT else p.POLLOUT;
}

/// Recheck foreground ownership on every wakeup. No partial line or
/// uncommitted byte leaves the queue while a timed reader is waiting.
pub fn read(buf: []u8, nonblocking: bool) (AccessError || error{WouldBlock})!usize {
    if (buf.len == 0) return 0;
    var clock = @import("line.zig").ReadClock{};
    var generation: u64 = 0;
    while (true) {
        var keys: [2]usize = undefined;
        var waiter = io_wait.Waiter{ .keys = &keys };
        waiter.watch(&state.input);
        defer waiter.cancel();
        const deadline = blk: {
            const guard = lock().lock();
            defer lock().unlock(guard);
            if (proc.current()) |caller| try checkLocked(caller, p.SIGTTIN);
            if (generation != state.generation) {
                generation = state.generation;
                clock = .{};
            }
            const n = state.input.committed;
            const until = clock.until(&state.modes, n, buf.len, time.uptimeUs());
            if (until == null or (nonblocking and n != 0)) return state.input.take(buf);
            if (nonblocking) return error.WouldBlock;
            break :blk until.?;
        };
        try waiter.waitInterruptible(deadline);
    }
}

/// Writes honor TOSTOP and use a coherent output mode for each chunk.
pub fn write(bytes: []const u8) AccessError!usize {
    const expand = blk: {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (state.modes.lflag & tty.TOSTOP != 0) {
            if (proc.current()) |caller| try checkLocked(caller, p.SIGTTOU);
        }
        break :blk state.modes.expandNewline();
    };
    output(bytes, expand);
    return bytes.len;
}
