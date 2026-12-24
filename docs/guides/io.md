# File transfers, locks, logs and watches

For examples that use `musl-test` or `dynamic-test`,
boot with `zig build run -Dprobes=true -j1`. Keep any other options shown
for the example. See [boot configurations](../getting-started.md#boot-configurations).

## File and pipe transfers

Run these commands in the interactive shell. The first prints `Cater` once and writes two matching files. The third appends a second line to just one copy.

```sh
echo Cater | tee /tmp/original | cat | tee /tmp/mirror | cat
cmp /tmp/original /tmp/mirror
echo saved | tee -a /tmp/mirror
pfiles -v | cat
musl-test --transfer-vectors
dynamic-test --transfer-tcp
```

[`tee`](../../userspace/apps/files/tee.zig) copies its input to standard output and up to 32 files. Use `-a` to append, `-i` to ignore SIGINT and `--` before a path starting with a dash. If one file fails, the other outputs continue. A private intermediate pipe keeps competing readers from changing the bytes sent to the file. The tool checks for the same input file before truncating a destination. [`cat`](../../userspace/apps/files/cat.zig) accepts `-` for standard input and uses `splice` on supported pipe paths. [`cp`](../../userspace/apps/files/cp.zig) uses `copy_file_range` and retains the buffered path for generated files.

The shell groups up to eight stages in one job and applies output redirection to the last command. Use `pfiles -v` to see queued bytes and capacity on either end of a pipe. The [transfer calls](../userspace/files.md#file-and-pipe-transfers) move up to 4096 bytes per call. They use kernel buffers and allow short results.

## Advisory locks

Use the same lock file in every command that updates a shared resource. In the guest shell, start a writer and a reader, then inspect the blocked reader before the writer exits.

```sh
flock -F /tmp/holder busybox sleep 8 &
flock -s /tmp/holder echo ready &
lslocks
lslocks -b
cat /proc/locks
wait
```

The writer holds an exclusive lock. The reader prints `ready` after the writer releases it. [`lslocks`](../../userspace/apps/files/lslocks.zig) pairs `WAIT` rows with the first conflicting `HELD` row by ID. Use `-p pid` or `-i inode` to filter and `-n` to omit the header. Open file description (OFD) ranges show PID `-1`. The [snapshot](../subsystems/filesystem.md#advisory-locks) is local to this boot.

[`flock`](../../userspace/apps/files/flock.zig) waits by default. Use `-n` for an immediate attempt or `-w 250ms` for a deadline. `-E 75` sets the conflict exit code. `-F` replaces the launcher with the command. With `-o` only the waiting parent retains the lock across exec. A lone descriptor number operates on an inherited file, so `flock -u 3` releases its whole-file lock.

```sh
flock -w 250ms -E 75 /tmp/holder -c 'echo saved >> /tmp/log'
flock --start 16 --length 8 /tmp/index lslocks
musl-test --locks-wait
dynamic-test --locks-race
```

`--fcntl`, `--start` or `--length` selects an OFD byte range. Length zero includes future growth. [Process and OFD ranges](../userspace/files.md#advisory-locks) can block each other. Whole-file `flock` uses an independent set of locks. All three are advisory. A program can still read and write without requesting a lock.

## System logs

Inspect boot diagnostics, write an application record and follow new warnings for up to ten idle seconds.

```sh
dmesg -k --count 10
logger -k -p local0.warn -t worker queue full
dmesg -u -f local0 -l warn+
dmesg -W -l warn+ --timeout 10s
```

[`dmesg`](../../userspace/apps/monitoring/dmesg.zig) normally starts at the last clear mark. `--all` starts at the oldest retained entry. `-w` follows after replay and `-W` starts at the end. `-t` omits timestamps, `-r` prints numeric priorities and `--stats` reports the byte capacity and unread classic stream size. `-C` and `-c` advance the clear mark, with `-c` also printing the classic snapshot. `-D`, `-E` and `-n 1` through `-n 8` control kernel console output. User messages stay off the console.

Start the foreground [receiver](../../userspace/services/syslogd.zig) as a shell job. Wait for `listening /dev/log` before sending. It releases the socket after two datagrams. `--timeout` returns 124 on idle expiry.

```sh
syslogd -v -O /data/messages -s 64 -b 2 --count 2 --timeout 30s &
logger -p daemon.notice -t backup starting
busybox logger -t backup finished
wait
tail -n 2 /data/messages
```

The default file is `/tmp/messages`. `-s` sets the rotation size in KiB. `-b 2` keeps `.0` and `.1`, newest first. `-b 0` truncates in place and `-s 0` disables rotation. A single large message stays intact in an empty file. `SIGHUP` reopens the file after an external rename. `SIGINT` and `SIGTERM` stop the service. `-O -` selects stdout and `-K` forwards to `/dev/kmsg`. `-l warn` accepts warnings and more urgent records. Every output line identifies the sender using kernel-provided credentials.

[`logger`](../../userspace/apps/core/logger.zig) reads stdin by line if given no text. Its 960-byte limit includes the priority prefix and tag. `-s` also prints to stderr. Use `-u path` on both tools to select another local socket in RAM. The pinned BusyBox receiver needs `busybox syslogd -n -L -O /tmp/busy.log` for local delivery. It can leave `/dev/log` behind. Check `netstat -x` and remove a stale name with `busybox rm /dev/log` only after its owner has stopped.

The [log interfaces](../userspace/files.md#system-logs) retain 256 records. Slow readers get a loss indication. Only files on the data disk survive reboot.

## File notifications and log following

Watch a directory in the guest. Wait for `watch 1 /tmp/changes` before starting the writer. The move pair shares a nonzero cookie. The monitor exits after four records.

```sh
mkdir /tmp/changes
inotify -v -n 4 -t 30s -e create,move,delete /tmp/changes &
echo first > /tmp/changes/a
mv /tmp/changes/a /tmp/changes/b
rm /tmp/changes/b
wait
```

[`inotify`](../../userspace/apps/files/inotify.zig) prints the watch number, event names, cookie and path. It escapes nonprinting bytes and backslashes. Repeat `-e` to combine filters. `-x` excludes later activity on unlinked children. The idle timeout returns 124. Queue overflow exits with status 1 because a fresh scan is required. Use `pfiles -v PID` to inspect queued bytes and watch counts. BusyBox supports `busybox inotifyd - /tmp/changes:ndx`.

```sh
tail -n 5 /etc/motd
echo example | tail -c 4
tail -n +2 /proc/meminfo
timeout 30s tail -F -n0 /tmp/changes/log &
echo one > /tmp/changes/log
mv /tmp/changes/log /tmp/changes/old
echo two > /tmp/changes/log
wait
```

[`tail`](../../userspace/apps/files/tail.zig) prints the last ten lines by default. Counts beginning with `+` start at a one-based line or byte. Use `-q` or `-v` to suppress or force headers on multiple inputs. For a single regular file, `-f` follows the original open description through a rename. `-F` follows the name and retries missing files. It reads a replacement from the beginning. After detecting a smaller file it resumes at zero. A truncate followed by a fast rewrite past the old offset can escape size checks.

[File watches](../userspace/files.md#file-notifications) cover direct children and individual inodes on RAM, FAT volumes and the boot archive. Try `musl-test --notify-moves` and `dynamic-test --notify-race`. The queues live for one boot.
