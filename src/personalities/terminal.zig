//! Layer 4 Linux terminal ioctl translation. Copy fixed wire records only
//! while the terminal's lifecycle lock is released. All operations retain
//! their descriptor until the final user copy completes.

const p = @import("../abi/posix.zig");
const tty = p.tty;
const copy = @import("../mm/usercopy.zig");
const proc = @import("../subsystems/proc/process.zig");
const vfs = @import("../subsystems/vfs/mod.zig");
const Handle = @import("../subsystems/tty/pty.zig").Handle;

fn openPeer(caller: *proc.Process, handle: Handle, raw: u64) !i64 {
    const path = try handle.peer();
    defer path.release();
    const flags: u32 = @truncate(raw);
    if (flags & ~(p.O_ACCMODE | p.O_NOCTTY | p.O_NONBLOCK | p.O_CLOEXEC | p.O_LARGEFILE) != 0 or
        flags & p.O_ACCMODE == p.O_ACCMODE) return error.InvalidArgument;
    const fd = try caller.fd_table.reserveFd();
    errdefer caller.fd_table.finishReservation(fd, null, false);
    const file = try vfs.openNode(path, flags);
    defer file.release();
    caller.fd_table.finishReservation(fd, file, flags & p.O_CLOEXEC != 0);
    return fd;
}

/// Translate Linux ioctl numbers as unsigned 32-bit values. Some musl
/// callers sign-extend commands carrying an encoded pointer direction.
pub fn ioctl(caller: *proc.Process, handle: Handle, command: u64, arg: u64) !i64 {
    const request: u32 = @truncate(command);
    const term = handle.term;
    const space = caller.image.space;
    switch (request) {
        p.TIOCGWINSZ => try copy.writeUserValue(p.Winsize, space, arg, &term.size()),
        tty.TIOCSWINSZ => term.resize(try copy.readUserValue(p.Winsize, space, arg)),
        tty.TCGETS => try copy.writeUserValue(tty.Termios, space, arg, &term.modes()),
        tty.TCSETS, tty.TCSETSW, tty.TCSETSF => {
            const modes = try copy.readUserValue(tty.Termios, space, arg);
            try term.configure(caller, modes, request == tty.TCSETSF);
        },
        tty.TCFLSH => try term.flush(caller, arg),
        tty.TCSBRK => if (arg == 0) return error.NotTerminal,
        tty.FIONREAD => try copy.writeUserValue(i32, space, arg, &term.available(handle.master)),
        tty.TIOCGPTN => try copy.writeUserValue(u32, space, arg, &try handle.number()),
        tty.TIOCGPTPEER => return openPeer(caller, handle, arg),
        tty.TIOCSPTLCK => _ = try handle.slaveLock(try copy.readUserValue(i32, space, arg) != 0),
        tty.TIOCGPTLCK => try copy.writeUserValue(i32, space, arg, &try handle.slaveLock(null)),
        tty.TIOCPKT => _ = try handle.packet(try copy.readUserValue(i32, space, arg) != 0),
        tty.TIOCGPKT => try copy.writeUserValue(i32, space, arg, &try handle.packet(null)),
        tty.TIOCSIG => try handle.signal(@truncate(arg)),
        tty.TIOCEXCL, tty.TIOCNXCL => _ = try handle.exclusive(request == tty.TIOCEXCL),
        tty.TIOCGEXCL => try copy.writeUserValue(i32, space, arg, &try handle.exclusive(null)),
        tty.TIOCOUTQ => try copy.writeUserValue(i32, space, arg, &@as(i32, 0)),
        tty.TCXONC => try handle.flow(caller, arg),
        tty.TIOCSCTTY => {
            if (handle.master) return error.NotTerminal;
            try term.acquire(caller);
        },
        tty.TIOCNOTTY => try term.detach(caller),
        tty.TIOCGPGRP, tty.TIOCGSID => {
            const id = try term.owner(caller, request == tty.TIOCGSID, handle.master);
            try copy.writeUserValue(u32, space, arg, &id);
        },
        tty.TIOCSPGRP => try term.foreground(caller, try copy.readUserValue(i32, space, arg)),
        else => return error.NotTerminal,
    }
    return 0;
}
