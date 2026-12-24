# Terminal control and session recording

## Terminal control

The initial session controls `/dev/console`. Its members can also open `/dev/tty`. Fork and native spawn inherit the association and exec preserves it. `setsid` or a nonleader's `TIOCNOTTY` removes that process's association. Opening the alias then returns `ENXIO`. An eligible session leader may use [TIOCSCTTY](https://man7.org/linux/man-pages/man2/TIOCSCTTY.2const.html) on an unowned console. Stealing it from another session is unsupported. Leader exit or detachment clears the session's association, flushes input and sends `SIGHUP` then `SIGCONT` to the foreground group.

| [Linux control](../../abi/linux/terminal.zig) | Cater behavior |
| --- | --- |
| `TCGETS`, `TCSETS`, `TCSETSW`, `TCSETSF` | Copy the 36-byte kernel [termios](https://man7.org/linux/man-pages/man3/termios.3.html) record. Writes drain synchronously. The flushing variant drops pending input. Only line discipline zero is available. |
| `TCFLSH`, `TCSBRK`, `FIONREAD` | Validate the queue selector, support `tcdrain` and count readable bytes. An empty EOF mark wakes a reader without contributing a byte. |
| `TIOCGPGRP`, `TIOCSPGRP`, `TIOCGSID` | Query the controlling session or its [foreground group](https://man7.org/linux/man-pages/man3/tcsetpgrp.3.html). The new group must exist in that session. |
| `TIOCGWINSZ`, `TIOCSWINSZ` | Store the [window dimensions](https://man7.org/linux/man-pages/man2/TIOCGWINSZ.2const.html) in software. An actual change sends `SIGWINCH` to the foreground group. |

The [input discipline](../../kernel/tty/line.zig) holds 4096 entries shared by completed records and a partial line. Canonical input reserves space for a terminator. Reads stop at a line boundary, a configured EOF or the caller's byte limit. Editing supports UTF-8 character erase, word erase, line kill and literal input. The supported translation flags include `ICRNL`, `IGNCR`, `INLCR`, `ISTRIP` and output `OPOST|ONLCR`. Input, quit and suspend characters signal the current foreground group with `ISIG` enabled. They discard pending input unless `NOFLSH` is set. Baud and hardware control fields are descriptive. The serial console has no modem control, software flow control or automatic host window tracking.

| Noncanonical `VMIN` | `VTIME` in tenths of a second | Completion |
| --- | --- | --- |
| 0 | 0 | Immediately return the available bytes, including zero. |
| Positive | 0 | Wait for the smaller of `VMIN` and the request size. |
| 0 | Positive | Wait for the first byte or return zero at the deadline. |
| Positive | Positive | Wait for the first byte without a timer. Each further byte restarts the interval until the minimum or timeout. |

`O_NONBLOCK` returns queued bytes or `EAGAIN` when a wait would be needed. A background read sends `SIGTTIN` to its group. Blocking or ignoring that signal makes the read fail with `EIO`. A background mode change or foreground transfer sends `SIGTTOU`. The same rule applies to output when `TOSTOP` is set. Masked or ignored `SIGTTOU` permits the operation. An orphaned group gets `EIO` when a terminal stop would otherwise be required. Stops preserve the original monotonic deadline for [interrupted sleeps](https://man7.org/linux/man-pages/man2/restart_syscall.2.html). A caught signal can still interrupt a sleep and return the remaining time.

The [shell](../../userspace/shell/jobs.zig) blocks its control signals and watches a signal descriptor beside stdin. A shared [launch gate](../../userspace/sdk/job_gate.zig) keeps children from executing before both sides have joined the pipeline group and the foreground transfer has completed. Wait records belong to individual PIDs, including when a leader exits before another member. `timeout -g` can lend its terminal to its child group and reflect a stop to the supervising shell. Normal exits preserve deliberate changes made by `stty`.

musl resolves the device name through [readlinkat](https://man7.org/linux/man-pages/man2/readlink.2.html) on [`/proc/self/fd/N`](processes.md#process-inspection). The result is truncated to the output size without a trailing NUL. A retained vnode follows renames.

Suites 76–79 run both [Linux terminal probes](../../userspace/probes/linux/terminal.c), both BusyBox builds and a real [serial dialogue](../../tools/qemu/terminal_script.zig). The host waits for each shell character echo before sending the next character. Silent and binary inputs use a separate 20 ms spacing. Each guest must acknowledge the expected sequence, restore the parent group and settings, and leave no waitable child. Try the [interactive examples](../guides/terminal.md#terminal-and-shell-jobs).

## Pseudoterminals

A [Unix98 pseudoterminal](https://man7.org/linux/man-pages/man7/pty.7.html) has a master for a supervisor and a slave for the program. Opening `/dev/ptmx` creates a locked `/dev/pts/N`. A fresh slave starts in canonical mode with echo, `IXON` and a zero-sized window. A master write becomes input to the line discipline. Slave output and input echo return to the master. A caller can use [`openpty` or `forkpty`](https://man7.org/linux/man-pages/man3/openpty.3.html) with either bundled musl runtime.

| Operation | Behavior |
| --- | --- |
| `TIOCGPTN`, `TIOCSPTLCK`, `TIOCGPTLCK` | Query the index or change and inspect the open lock. Opening a locked slave returns `EIO`. Existing opens remain usable. |
| [`TIOCGPTPEER`](https://man7.org/linux/man-pages/man2/TIOCGPTPEER.2const.html) | Open the peer through a retained master. Supports access mode, `O_NOCTTY`, `O_NONBLOCK`, `O_CLOEXEC` and `O_LARGEFILE`. A full descriptor table returns `EMFILE` before opening the peer. |
| `TIOCEXCL`, `TIOCNXCL`, `TIOCGEXCL` | Set, clear or query slave exclusivity. New opens of an exclusive slave return `EBUSY`. |
| [`TIOCPKT`, `TIOCGPKT`](https://man7.org/linux/man-pages/man2/TIOCPKT.2const.html) | Master packet mode prefixes data with zero. Control reads return one status byte. Flush, stop, start and changes in default flow characters generate status. Pending control sets `POLLPRI` and wakes exceptional `select` and priority epoll interests. |
| `TCXONC`, `TIOCSIG` | Suspend or resume output, send a flow byte or inject `SIGINT`, `SIGQUIT` or `SIGTSTP` into the foreground group. With `IXON` enabled, unquoted stop and start bytes work even at input capacity. |
| `FIONREAD`, `TIOCOUTQ` | Read the available payload count, excluding packet tags, or the driver backlog. Transmission to the opposite queue is synchronous, so the latter reports zero. |

A session leader without a controlling terminal can acquire a readable, unowned slave on open. Use `O_NOCTTY` to suppress this and [`TIOCSCTTY`](https://man7.org/linux/man-pages/man2/TIOCSCTTY.2const.html) for explicit acquisition. Each `/dev/tty` open stays with that terminal across later detachment and reassignment. A master can inspect the peer session and foreground group and resize the window without joining the session. The [SDK](../../userspace/sdk/pty.zig) exposes `open`, `number`, `name`, `setLocked`, `resize`, `login` and `fork`. Use `fork` from a single-threaded launcher. It waits for the child to install standard descriptors before reporting success.

Each direction has 4096 slots. A full queue can cause a short write or `EAGAIN`. Output expansion never splits a CR LF pair. The master can drain remaining output after the last slave closes, then reads return `EIO` until the slave reopens. The final master close removes the numbered path, hangs up the session and wakes blocked readers and writers. Slaves then read EOF and writes return `EIO`. The system has one [device namespace](../subsystems/drivers.md#pseudoterminal-lifetime) with 16 pairs, no separate devpts mounts and no hardware modem control.

[Suites 117–125](../../userspace/tests/pty.zig) test the SDK, descriptor transfer, standard stream replacement, snapshots and a [BusyBox recording](../guides/terminal.md#pseudoterminals). The [musl probes](../../userspace/probes/linux/pty.c) accept `--pty`, `--pty-control`, `--pty-session`, `--pty-jobs`, `--pty-packets`, `--pty-pressure`, `--pty-wait` and `--pty-pool`. Run the pool probe with no other pairs allocated. Interactive `sh` keeps Cater job control. `/bin/sh -c` invokes the pinned BusyBox shell with the original arguments and environment.

## Recording and playback

[`script`](../../userspace/apps/terminal/script.zig) starts an interactive shell, a shell command with `-c` or an explicit program and arguments after `--`. It owns the master of a new controlling session. Run it in the foreground with standard streams open. `-e` returns the child's status, including 128 plus the signal number. Invalid options return 2, recorder errors return 125 and a failed exec returns 126 or 127 with `-e`.

The [relay](../../userspace/apps/terminal/relay.zig) saves the outer terminal, passes its original modes and size to the slave and switches the outer terminal to raw mode. It polls the master, standard streams and a signal descriptor. A resize updates the peer and signals its foreground job. A stopped child causes the recorder to restore the outer terminal and stop itself. Foreground resume restores raw input and continues the child. Shell jobs support Ctrl+Z inside a recording. A directly launched session leader forms an orphaned group and ignores default job-control stops. `SIGSTOP` still works. The recorder forwards `SIGINT` and `SIGQUIT` to the inner foreground group. `SIGTERM` and `SIGHUP` also reach the session leader with a 500 ms grace period before escalation. The relay drains output queued at child exit even if other processes retain the slave.

Pipe input disables initial echo. At EOF the relay sends two enabled EOF characters in canonical mode so a final unterminated line and the subsequent empty read can both complete. A raw PTY has no input half-close. Give such applications an explicit end command. Echoed input appears in the output. There is no independent keystroke log.

[Transcripts](../../userspace/apps/terminal/transcript.zig) hold only raw terminal output. Each classic [`script` timing record](https://man7.org/linux/man-pages/man1/script.1.html) contains elapsed seconds with six fractional digits, a space, the positive byte count and LF. The static BusyBox applets read and write this format. The recorder checks regular files and inode identities before truncation. Use a single writer. `-a` validates a supplied timing file before appending. On a failed block write, both files are truncated to their last complete offsets. `-f` syncs after each block. A crash between writes can still leave a mismatched pair.

[`scriptreplay`](../../userspace/apps/terminal/scriptreplay.zig) checks all timing lines and cumulative lengths before playback. `--check` reports block count, bytes and original duration. Keep both files unchanged until replay finishes. The [divisor and delay cap](https://man7.org/linux/man-pages/man1/scriptreplay.1.html) apply to each interval. The player accumulates absolute monotonic deadlines and copies data in blocks of at most 4096 bytes. It accepts classic output-only timings up to 80 bytes per line. Multi-stream logs and terminal emulation remain outside this format.

[Suites 126–133](../../userspace/tests/recording.zig) include [scripted serial input](../../tools/qemu/terminal_script.zig), a recording carried across two boots and [musl tests](../../userspace/probes/linux/recording.c) for resize, silent input, suspend and resume, binary streams, shutdown and file limits. See [shell examples](../guides/terminal.md#recording-a-terminal-session).
