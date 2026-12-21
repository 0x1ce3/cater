//! Layer 4 Linux terminal ioctl translation. Copy fixed wire records only
//! while the terminal's lifecycle lock is released. All operations retain
//! their descriptor until the final user copy completes.

const p = @import("../abi/posix.zig");
const tty = p.tty;
const copy = @import("../mm/usercopy.zig");
const proc = @import("../subsystems/proc/process.zig");
const serial = @import("../subsystems/tty/console.zig");

/// Translate a request after the caller has verified the console vnode.
pub fn ioctl(caller: *proc.Process, request: u64, arg: u64) !i64 {
    const console = serial.device();
    const space = caller.image.space;
    switch (request) {
        p.TIOCGWINSZ => try copy.writeUserValue(p.Winsize, space, arg, &console.size()),
        tty.TIOCSWINSZ => console.resize(try copy.readUserValue(p.Winsize, space, arg)),
        tty.TCGETS => try copy.writeUserValue(tty.Termios, space, arg, &console.modes()),
        tty.TCSETS, tty.TCSETSW, tty.TCSETSF => {
            const modes = try copy.readUserValue(tty.Termios, space, arg);
            try console.configure(caller, modes, request == tty.TCSETSF);
        },
        tty.TCFLSH => try console.flush(caller, arg),
        tty.TCSBRK => if (arg == 0) return error.NotTerminal,
        tty.FIONREAD => try copy.writeUserValue(i32, space, arg, &console.available(false)),
        tty.TIOCSCTTY => try console.acquire(caller),
        tty.TIOCNOTTY => try console.detach(caller),
        tty.TIOCGPGRP, tty.TIOCGSID => {
            const id = try console.owner(caller, request == tty.TIOCGSID, false);
            try copy.writeUserValue(u32, space, arg, &id);
        },
        tty.TIOCSPGRP => try console.foreground(caller, try copy.readUserValue(i32, space, arg)),
        else => return error.NotTerminal,
    }
    return 0;
}
