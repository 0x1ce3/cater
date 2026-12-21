//! PID 1 interactive bootstrap (`/bin/init`).
//!
//! Displays `/etc/motd`, spawns `/bin/sh` as an
//! interactive session, and reaps orphaned zombie processes in a loop.

const cater = @import("cater");
const posix = cater.abi.posix;

/// PID 1 entry point.
pub fn main(_: []const [:0]const u8) u8 {
    printMotd();
    var initial: posix.tty.Termios = .{};
    _ = cater.posix.tcgetattr(0, &initial);

    const envp = [_:null]?[*:0]const u8{
        "PATH=/bin",
        "TERM=ansi",
        null,
    };
    const sh_argv = [_:null]?[*:0]const u8{
        "/bin/sh",
        null,
    };

    while (true) {
        const pid = cater.posix.fork();
        if (pid == 0) {
            _ = cater.posix.execve("/bin/sh", &sh_argv, &envp);
            cater.io.eprint("init: failed to exec /bin/sh\n", .{});
            cater.posix.exitGroup(127);
        }
        if (pid < 0) {
            cater.io.eprint("init: fork failed ({d})\n", .{pid});
            return 1;
        }

        // Reap children (both `/bin/sh` and any reparented orphans).
        while (true) {
            var wstatus: i32 = 0;
            const reaped = cater.posix.wait4(-1, &wstatus, 0);
            if (reaped < 0) break;
            if (reaped == pid) {
                // An uncatchable signal can bypass the shell's cleanup.
                // Reclaim the console before its next child inherits it.
                const mask = posix.signalBit(posix.SIGTTOU);
                var old: u64 = 0;
                _ = cater.posix.sigprocmask(posix.SIG_BLOCK, &mask, &old);
                _ = cater.posix.tcsetpgrp(0, @intCast(cater.posix.getpgid(0)));
                _ = cater.posix.tcsetattr(0, posix.tty.TCSETSF, &initial);
                _ = cater.posix.sigprocmask(posix.SIG_SETMASK, &old, null);
                const code = (wstatus >> 8) & 0xFF;
                cater.io.print("init: /bin/sh exited (code={d}); respawning...\n", .{code});
                break;
            }
        }
    }
}

fn printMotd() void {
    const fd_rc = cater.posix.open("/etc/motd", posix.O_RDONLY, 0);
    if (fd_rc < 0) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = cater.posix.close(fd);

    var buf: [256]u8 = undefined;
    const n = cater.posix.read(fd, &buf);
    if (n > 0) {
        cater.io.writeAll(1, buf[0..@intCast(n)]);
    }
}
