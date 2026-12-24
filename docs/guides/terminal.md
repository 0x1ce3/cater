# Sessions, terminals and shell jobs

For examples that use `musl-test` or `dynamic-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## Process groups and sessions

Run these commands in the Cater shell to inspect related programs and limit a shell job.

```sh
ps
ps -p 1
ps -g 0
setsid -w ps -s 0
setsid -f -w echo done
timeout -g -v -k 100ms 400ms busybox sh -c '(trap "" TERM; exec /bin/busybox sleep 5) & wait'
```

[`ps`](../../userspace/apps/process/ps.zig) shows the PID, parent, process group, session, thread count, state and command. Filter by PID with `-p`, group with `-g` or session with `-s`. Zero selects the corresponding ID of `ps`. A running process can be waiting for input. A zombie has exited and still has a status for its parent.

[`setsid`](../../userspace/apps/process/setsid.zig) starts a new session. It forks if the caller leads a group or if you pass `-f`. With `-w` it waits for a forked command and returns its status. In the final example the shell receives `TERM` and the remaining worker receives `KILL` after the grace period. Workers that start a separate session leave the monitored group. See [process groups and child waits](../userspace/processes.md#process-groups-and-child-waits) for the SDK and Linux interfaces.

## Pseudoterminals

Run these from the Cater shell. [`tty -v`](../../userspace/apps/terminal/tty.zig) displays the terminal attached to standard input, its window size and controlling session. `tty -s` returns success for a terminal without printing anything. `tty -a` takes a snapshot of the console and allocated pairs.

```sh
tty -v
busybox script -q -c 'tty -a' /tmp/session
cat /tmp/session
tty -a
musl-test --pty-session
dynamic-test --pty-pressure
```

During the recording, the inventory shows both `/dev/console` and `/dev/pts/0` on an otherwise idle guest. The two rows have different session and foreground group IDs. The numbered row disappears after the last close. `OPEN` counts separate slave opens. `IN` and `OUT` count readable input and queued output bytes.

Cater supports [16 pseudoterminal pairs](../userspace/terminal.md#pseudoterminals), each with independent line editing, signals, read timers and flow control. `/bin/sh -c` uses the bundled BusyBox ash for shell scripts. Running `sh` interactively starts the Cater shell.

## Recording a terminal session

Run [`script`](../../userspace/apps/terminal/script.zig) with no command to open a Cater shell on a new terminal. Type `exit` to finish. By default the output goes to `/tmp/typescript`. Choose paths under `/data` to keep the recording after reboot.

```sh
script -qet /tmp/demo.tim /tmp/demo.out -- tty -v
scriptreplay --check /tmp/demo.tim /tmp/demo.out
scriptreplay -d 2 -m 1 /tmp/demo.tim /tmp/demo.out
script -qat /tmp/demo.tim /tmp/demo.out -c 'echo done'
busybox scriptreplay /tmp/demo.tim /tmp/demo.out 4
```

The first command records a nested terminal's settings. [`scriptreplay --check`](../../userspace/apps/terminal/scriptreplay.zig) verifies the timing table and byte count without displaying the recording. The third command plays at twice the speed with at most one second between blocks. Use `-m0` to skip waits. The last two commands append to the same recording and play it with the static BusyBox applet.

`script -q` hides notices. Add `-e` to return the command's status or `-f` to sync after each block. The log includes terminal echo and control sequences. Keep recordings private and replay only trusted files. See [session behavior and file format](../userspace/terminal.md#recording-and-playback).

## Terminal and shell jobs

Boot with `zig build run` and type into QEMU's serial terminal. Run `cat | cat` and press **Ctrl+Z**. The shell reports a stopped job. Use the number it prints in place of `%1`.

```sh
jobs
bg %1
wait %1
fg %1
```

The first `cat` tries to read in the background, so the terminal stops the pipeline again. After `fg`, enter a line and press **Ctrl+C** to interrupt the whole pipeline. **Ctrl+\** sends the quit signal. **Ctrl+D** ends an empty read. At an empty shell prompt it exits the shell and PID 1 starts a new one.

```sh
busybox sleep 60 &
jobs
kill -STOP %1
wait %1
bg %1
kill %1
wait %1
busybox tty
busybox stty -a
musl-test --terminal
dynamic-test --terminal-jobs
```

A final unquoted `&` starts an external command or pipeline in the background. The [shell](../../userspace/shell/jobs.zig) tracks 16 jobs with up to eight commands each. `fg` and `bg` default to the most recently launched active job. `wait` without arguments waits for each job to finish or stop. Interrupting `wait` leaves those jobs intact. `kill` accepts a positive PID or a job number prefixed with `%`. It sends `TERM` unless you specify a signal.

**Backspace** deletes a character, **Ctrl+W** erases a word, **Ctrl+U** clears the line and **Ctrl+V** quotes the next byte. The shell accepts up to 256 bytes per command line. A stopped application gets its [terminal modes](../userspace/terminal.md#terminal-control) back on `fg`. The shell restores its own settings after an interrupt. Use `timeout -g 30 cat` to set a deadline or `time -v cat` to measure the session.
