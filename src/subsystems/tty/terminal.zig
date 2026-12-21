//! Layer 3 terminal discipline shared by serial and pseudoterminal slaves.
//! The process lifecycle lock protects association, modes, line editing and
//! queue publication. No caller may block or copy user memory under it.

const std = @import("std");
const p = @import("../../abi/posix.zig");
const tty = p.tty;
const io_wait = @import("../../ke/sync/io_wait.zig");
const time = @import("../../ke/time.zig");
const proc = @import("../proc/process.zig");
const line = @import("line.zig");
const Output = @import("output.zig").Output;
const Process = proc.Process;
const lock = proc.lifecycleLock;
const AccessError = error{ Interrupted, IoError };
const IoError = AccessError || error{WouldBlock};

/// Physical or virtual terminal with stable storage through the last open
/// description. Session references are cleared before a slot is reused.
pub const Terminal = struct {
    session: u32 = 0,
    foreground_group: u32 = 0,
    window: p.Winsize = .{ .rows = 24, .cols = 80 },
    mode: tty.Termios = .{},
    input: line.Input = .{},
    generation: u64 = 0,
    transport: ?*Output = null,
    exclusive: bool = false,

    /// Test a retained controlling-terminal association.
    pub fn associatedLocked(self: *Terminal, caller: *Process) bool {
        return caller.controlling_tty == self and self.session == caller.membership.sid;
    }

    /// Establish the boot console or attach a new session to an idle terminal.
    pub fn initializeLocked(self: *Terminal, leader: *Process) void {
        std.debug.assert(leader.controlling_tty == null and self.session == 0);
        self.session = leader.membership.sid;
        self.foreground_group = leader.membership.pgid;
        leader.controlling_tty = self;
    }

    /// Opening a slave without O_NOCTTY can establish a controlling terminal.
    pub fn openedLocked(self: *Terminal, caller: *Process, flags: u32) void {
        if (flags & p.O_NOCTTY == 0 and flags & p.O_ACCMODE != p.O_WRONLY and
            caller.pid == caller.membership.sid and caller.controlling_tty == null and self.session == 0)
            self.initializeLocked(caller);
    }

    /// A terminal can have one controlling session. Stealing is unsupported.
    pub fn acquire(self: *Terminal, caller: *Process) !void {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (self.hungLocked()) return error.IoError;
        if (caller.pid != caller.membership.sid) return error.GroupDenied;
        if (self.associatedLocked(caller)) return;
        if (caller.controlling_tty != null or self.session != 0) return error.GroupDenied;
        self.initializeLocked(caller);
    }

    /// Leader exit, detachment or master hangup releases the whole session.
    pub fn releaseLocked(self: *Terminal) void {
        const fg = self.foreground_group;
        if (self.session != 0) {
            for (proc.tableLocked()) |entry| {
                const target = entry orelse continue;
                if (target.controlling_tty == self) target.controlling_tty = null;
            }
        }
        self.session = 0;
        self.foreground_group = 0;
        self.input.flush();
        if (self.transport) |out| io_wait.notifyEvents(out, p.POLLOUT);
        self.generation +%= 1;
        if (fg != 0) {
            proc.signal.groupLocked(fg, p.SIGHUP);
            proc.signal.groupLocked(fg, p.SIGCONT);
        }
        io_wait.notifyEvents(&self.input, 0);
    }

    /// A leader releases its whole session, other members drop only their link.
    pub fn detach(self: *Terminal, caller: *Process) !void {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (!self.associatedLocked(caller)) return error.NotTerminal;
        if (caller.pid == self.session) self.releaseLocked() else caller.controlling_tty = null;
    }

    /// The master can inspect the corresponding slave without owning it.
    pub fn owner(self: *Terminal, caller: *Process, session: bool, master: bool) !u32 {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (!master and !self.associatedLocked(caller)) return error.NotTerminal;
        if (session and self.session == 0) return error.NotTerminal;
        return if (session) self.session else self.foreground_group;
    }

    fn hungLocked(self: *Terminal) bool {
        return if (self.transport) |out| out.closed else false;
    }

    fn checkLocked(self: *Terminal, caller: *Process, sig: u32) AccessError!void {
        if (self.hungLocked()) return error.IoError;
        if (!self.associatedLocked(caller) or self.foreground_group == caller.membership.pgid) return;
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

    /// Mode and flow changes use job control even without TOSTOP.
    pub fn checkOutputLocked(self: *Terminal, caller: *Process) AccessError!void {
        return self.checkLocked(caller, p.SIGTTOU);
    }

    /// Give an existing job in the same session access to terminal input.
    pub fn foreground(self: *Terminal, caller: *Process, pgid: i32) !void {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (!self.associatedLocked(caller)) return error.NotTerminal;
        if (pgid < 0) return error.InvalidArgument;
        try self.checkLocked(caller, p.SIGTTOU);
        const group: u32 = @intCast(pgid);
        const sid = proc.groups.sessionLocked(group) orelse return error.NoProcess;
        if (sid != self.session) return error.GroupDenied;
        self.foreground_group = group;
        self.membershipChangedLocked();
    }

    /// Wake a blocked read to recheck the foreground group.
    pub fn membershipChangedLocked(self: *Terminal) void {
        io_wait.notifyEvents(&self.input, 0);
    }

    /// Snapshot the terminal window under the lifecycle lock.
    pub fn size(self: *Terminal) p.Winsize {
        const guard = lock().lock();
        defer lock().unlock(guard);
        return self.window;
    }

    /// Notify only the foreground job, and only when the size changes.
    pub fn resize(self: *Terminal, value: p.Winsize) void {
        const guard = lock().lock();
        defer lock().unlock(guard);
        if (std.meta.eql(self.window, value)) return;
        self.window = value;
        if (self.foreground_group != 0) proc.signal.groupLocked(self.foreground_group, p.SIGWINCH);
    }

    /// Snapshot all current line discipline settings.
    pub fn modes(self: *Terminal) tty.Termios {
        const guard = lock().lock();
        defer lock().unlock(guard);
        return self.mode;
    }

    /// Flush or convert pending input when changing mode.
    pub fn configure(self: *Terminal, caller: *Process, value: tty.Termios, discard: bool) !void {
        if (value.line != 0) return error.InvalidArgument;
        const guard = lock().lock();
        defer lock().unlock(guard);
        try self.checkLocked(caller, p.SIGTTOU);
        if (discard) {
            self.input.flush();
        } else if (self.mode.canonical() != value.canonical()) self.input.convert(value.canonical());
        if (self.transport) |out| {
            out.configure(&self.mode, &value);
            if (discard) out.flush(true, false);
            io_wait.notifyEvents(out, out.events() | p.POLLOUT);
        }
        self.mode = value;
        self.generation +%= 1;
        io_wait.notifyEvents(&self.input, self.eventsLocked());
    }

    /// Apply a validated flush selector to the two directions independently.
    pub fn flush(self: *Terminal, caller: *Process, which: u64) !void {
        if (which > 2) return error.InvalidArgument;
        const guard = lock().lock();
        defer lock().unlock(guard);
        try self.checkLocked(caller, p.SIGTTOU);
        if (which != 1) {
            self.input.flush();
            self.generation +%= 1;
        }
        if (self.transport) |out| {
            out.flush(which != 1, which != 0);
            io_wait.notifyEvents(out, out.events() | p.POLLOUT);
        }
        io_wait.notifyEvents(&self.input, if (which != 0) p.POLLOUT else 0);
    }

    /// Count readable bytes without consuming an EOF boundary or packet tag.
    pub fn available(self: *Terminal, master: bool) i32 {
        const guard = lock().lock();
        defer lock().unlock(guard);
        return @intCast(if (master) self.transport.?.count else self.input.available());
    }

    /// Edit a single byte and deliver its signal to the current job.
    pub fn receiveLocked(self: *Terminal, byte: u8) line.Effect {
        const effect = self.input.feed(&self.mode, byte);
        if (effect.signal != 0 and self.foreground_group != 0)
            proc.signal.groupLocked(self.foreground_group, effect.signal);
        return effect;
    }

    fn eventsLocked(self: *Terminal) u16 {
        var events: u16 = if (self.input.readable(&self.mode)) p.POLLIN else 0;
        if (self.transport) |out| {
            if (out.closed) return p.POLLIN | p.POLLOUT | p.POLLERR | p.POLLHUP;
            const needed: usize = if (self.mode.expandNewline()) 2 else 1;
            if (!out.stopped and out.free() >= needed) events |= p.POLLOUT;
        } else events |= p.POLLOUT;
        return events;
    }

    /// Each endpoint has its own key. Slave readiness is tied to input.
    pub fn poll(self: *Terminal, waiter: ?*io_wait.Waiter) u16 {
        if (waiter) |w| w.watch(&self.input);
        const guard = lock().lock();
        defer lock().unlock(guard);
        return self.eventsLocked();
    }

    /// Recheck ownership after each wake. Read timers never expose an
    /// uncommitted line. Slave reads see EOF after the master hangs up.
    pub fn read(self: *Terminal, buf: []u8, nonblocking: bool) IoError!usize {
        if (buf.len == 0) return 0;
        var clock = line.ReadClock{};
        var generation: u64 = 0;
        while (true) {
            var keys: [2]usize = undefined;
            var waiter = io_wait.Waiter{ .keys = &keys };
            waiter.watch(&self.input);
            defer waiter.cancel();
            const deadline = blk: {
                const guard = lock().lock();
                defer lock().unlock(guard);
                if (self.hungLocked()) return 0;
                if (proc.current()) |caller| try self.checkLocked(caller, p.SIGTTIN);
                if (generation != self.generation) {
                    generation = self.generation;
                    clock = .{};
                }
                const n = self.input.committed;
                const until = clock.until(&self.mode, n, buf.len, time.uptimeUs());
                if (until == null or (nonblocking and n != 0)) {
                    const count = self.input.take(buf);
                    if (self.transport) |out| io_wait.notifyEvents(out, p.POLLOUT);
                    return count;
                }
                if (nonblocking) return error.WouldBlock;
                break :blk until.?;
            };
            try waiter.waitInterruptible(deadline);
        }
    }

    /// Check TOSTOP and take one coherent mode snapshot for this write.
    pub fn writeModeLocked(self: *Terminal) AccessError!bool {
        if (self.hungLocked()) return error.IoError;
        if (self.mode.lflag & tty.TOSTOP != 0) {
            if (proc.current()) |caller| try self.checkLocked(caller, p.SIGTTOU);
        }
        return self.mode.expandNewline();
    }
};
