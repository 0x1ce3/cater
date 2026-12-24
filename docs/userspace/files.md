# Files, event descriptors and signals

## File and pipe transfers

The [SDK](../../userspace/sdk/posix.zig) exposes the Linux calls directly. Callers loop on short transfers. Each successful [transfer](../../kernel/syscalls/linux/transfers.zig) accepts at most 4096 bytes. Non-null offsets are signed 64-bit values and must be writable. They advance by the accepted count with no change to the corresponding open description. A null offset selects the shared cursor for a regular file. A bad offset pointer fails before delivery. Concurrent unmapping during the final copy back can still produce `EFAULT` after data has moved.

| Call | Sources and destinations | Important cases |
| --- | --- | --- |
| [`copy_file_range`](https://man7.org/linux/man-pages/man2/copy_file_range.2.html) | Regular files including RAM, FAT and ext volumes | Flags must be zero. Append destinations return `EBADF`. For a shared inode, the entire range after EOF and file size clipping must be disjoint, including bytes beyond this call's buffer. |
| [`sendfile`](https://man7.org/linux/man-pages/man2/sendfile.2.html) | A regular input, optional input offset and writable destination | Self-copy, append and negative offsets fail with `EINVAL`. An output pipe can take a short prefix. |
| [`splice`](https://man7.org/linux/man-pages/man2/splice.2.html) | At least one anonymous pipe. The other end may be a different pipe, a regular file, `/dev/null`, `/dev/zero`, a local stream or TCP over IPv4 or IPv6. | Offsets on streams return `ESPIPE`. The input retains any unaccepted bytes. |
| [`tee`](https://man7.org/linux/man-pages/man2/tee.2.html) | Two distinct pipes | Duplicate a prefix and leave the input readable. The caller must arrange to consume that prefix before duplicating the next one. |
| [`vmsplice`](https://man7.org/linux/man-pages/man2/vmsplice.2.html) | Up to 64 vectors, with direction selected by the pipe end | Gather on the write end and scatter on the read end. Invalid payloads do not consume a reservation. |

`SPLICE_F_NONBLOCK` applies to a single call and leaves the descriptor flags intact. `SPLICE_F_MOVE`, `SPLICE_F_MORE` and `SPLICE_F_GIFT` are accepted as hints. All paths copy through bounded buffers. User pages remain owned by their mappings. Blocking calls honor interruptions and [signal restart rules](processes.md#signal-delivery). A broken output pipe can raise `SIGPIPE`. Regular file writes also observe [`RLIMIT_FSIZE`](processes.md#resource-limits).

Use `fcntl(F_GETPIPE_SZ)` or `fcntl(F_SETPIPE_SZ)` on either end to read or change the [shared pipe capacity](../subsystems/filesystem.md#anonymous-pipes). The SDK provides `pipeCapacity` and `bytesAvailable`. The latter uses `ioctl(FIONREAD)`. `/proc/PID/fdinfo/N` reports `pipe-bytes` and `pipe-size` together. [Suites 217–228](../../userspace/tests/transfers.zig) include both [musl clients](../../userspace/probes/linux/transfers.c), independent and shared cursors, invalid vectors, socket backpressure, threaded resize and cross-boot comparisons.

## Advisory locks

The [SDK](../../userspace/sdk/posix.zig) provides `flock(fd, operation)` and `recordLock(fd, command, &lock)`. The latter passes the [32-byte Linux record](../../abi/linux/mod.zig) to `fcntl`. The signed 64-bit start and length occupy offsets 8 and 16. The signed PID begins at offset 24. Set `l_pid` to zero on input for all OFD commands.

| Interface | Request | Ownership and conflicts |
| --- | --- | --- |
| [`flock`](https://man7.org/linux/man-pages/man2/flock.2.html) | `LOCK_SH`, `LOCK_EX` or `LOCK_UN`, optionally `LOCK_NB` | The open file description owns the whole file lock. Independent opens compete. A conversion can lose the previous grant even when the new request fails. |
| [Process record locks](https://man7.org/linux/man-pages/man2/F_SETLK.2const.html) | `F_GETLK`, `F_SETLK`, `F_SETLKW` | Threads of a process share all grants on an inode. Closing any descriptor for that inode releases them. A forked child starts without process grants. |
| OFD record locks | `F_OFD_GETLK`, `F_OFD_SETLK`, `F_OFD_SETLKW` | The description owns its ranges. Process and OFD locks conflict even in the same process. Separate descriptions are distinct owners. |

Description locks survive `dup`, fork and descriptor passing until unlocked or the last reference goes away. Close-on-exec and descriptor replacement apply the same release rules as close. All three forms support regular files and directories. Shared locks coexist, while a writer excludes other owners of overlapping bytes in its lock family. The kernel never enforces these locks on data access.

The [personality](../../kernel/syscalls/linux/file_locks.zig) resolves `SEEK_SET`, `SEEK_CUR` and `SEEK_END` once. A positive length includes the starting byte. A negative length ends one byte before the start, and zero extends through future growth. A negative first byte gives `EINVAL`. Arithmetic beyond the representable offset gives `EOVERFLOW`. Reads require a readable descriptor and writes require a writable descriptor when setting a range. A query accepts either access mode and reports a conflicting absolute range, with PID `-1` for an OFD owner. A miss changes only `l_type` to `F_UNLCK`.

An immediate conflict returns `EAGAIN`. Blocking commands wait regardless of `O_NONBLOCK` and can return `EINTR` or restart after signal handling. Process wait cycles return `EDEADLK`. Whole-file and OFD requests have no cycle detection. A full [registry](../subsystems/filesystem.md#advisory-locks) returns `ENOLCK`. No mandatory locks, leases or remote lock manager are implemented.

Suites 229–240 exercise the SDK, [commands](../guides/io.md#advisory-locks), FAT32 across boots and [both musl clients](../../userspace/probes/linux/locks.c). They include queued descriptor rights, signal restart, concurrent close, six competing writers, exhausted split capacity and exit cleanup.

## System logs

The [Linux syslog syscall](https://man7.org/linux/man-pages/man2/syslog.2.html) and the [libc syslog API](https://man7.org/linux/man-pages/man3/syslog.3.html) use different transports. `cater.posix.klogctl` accesses kernel history. Musl `openlog` and `syslog` send AF_UNIX datagrams to a running receiver. [Start a receiver](../guides/io.md#system-logs) before using `logger` without `-k`.

| Kernel interface | Position and lifetime |
| --- | --- |
| `/dev/kmsg` | A fresh open starts at the oldest retained entry. `dup`, `fork` and descriptor transfer share a position. Reopening a descriptor path creates a new reader. |
| `/proc/kmsg` and `klogctl(2, ...)` | All readers share a byte position in the classic stream. The first record can be split across reads. A later record waits if it does not fit. |
| `klogctl(3, ...)` and `klogctl(4, ...)` | Return the newest whole classic lines that fit after the clear mark. Action 4 advances that mark through the sampled end only after successful copyout. |
| `klogctl(5, ...)` | Advance the clear mark without discarding history or consuming classic bytes. |

Actions 0 and 1 succeed without changing state. Actions 6 and 7 silence ordinary console diagnostics and restore the previous threshold. Action 8 sets a threshold from 1 through 8. The console emits kernel messages below that number. Actions 9 and 10 report unread classic bytes and the maximum snapshot size in bytes. The [ABI](../../abi/linux/kmsg.zig) gives each operation a name.

One successful `read` or `readv` from [`/dev/kmsg`](https://github.com/torvalds/linux/blob/v6.18/Documentation/ABI/testing/dev-kmsg) returns one `priority,sequence,microseconds,flags;text` line. The flags field is currently `-`. `SEEK_SET`, `SEEK_DATA` and `SEEK_END` with offset zero select the oldest entry, the clear mark and the next future entry. Other offsets fail with `ESPIPE`. Unsupported origins fail with `ENXIO`. An undersized buffer gets `EINVAL` with the record still pending. Both streams reject positional reads and mappings. Nonblocking reads on an empty stream return `EAGAIN`. Blocking reads support signals and restart.

Readers may use poll or epoll. A reader overtaken by the ring observes `POLLIN | POLLERR | POLLPRI`. Its next read returns `EPIPE` and moves the cursor to the oldest remaining entry. The [SDK reader](../../userspace/sdk/logs.zig) reports `Overrun` and borrows its own buffer until the next read. `next(0)` drains, `next(null)` waits and a positive timeout is in nanoseconds.

Each write to `/dev/kmsg` accepts at most 960 input bytes and 960 escaped text bytes. One trailing newline is optional. A decimal priority in angle brackets selects the facility and severity. Missing or invalid prefixes use `user.warning`. The kernel reserves facility zero and maps attempted userspace writes to the user facility. Control bytes, backslashes and bytes outside printable ASCII are escaped. Applications cannot select a kernel console sink.

[Suites 257–272](../../userspace/tests/logging.zig) exercise the commands, both BusyBox builds, FAT32 archives and [both musl clients](../../userspace/probes/linux/logs.c). They check partial classic reads, failed copyout, filtering, overrun, restart, four concurrent writers, shared readers, verified credentials and replacement sockets. The receiver runs in the foreground. Its optional count includes filtered datagrams. There is no automatic startup or remote forwarding.

## File notifications

The [inotify ABI](../../abi/linux/inotify.zig) uses Linux asm-generic syscall numbers 26–28. [`inotifyInit1`](../../userspace/sdk/posix.zig) accepts `O_NONBLOCK` and `O_CLOEXEC`. The returned read-only descriptor supports `dup`, fork, descriptor passing, `F_SETFL`, `FIONREAD`, `poll`, `select` and epoll. Aliases compete for the same stream. A separate open queue receives an independent copy.

Use `inotifyAddWatch(fd, path, mask)` to obtain a positive watch descriptor. Relative names use the caller's working directory. A second request for the same inode replaces its mask unless `IN_MASK_ADD` extends it or `IN_MASK_CREATE` rejects it with `EEXIST`. Combining the two, passing zero or specifying unknown bits returns `EINVAL`. Defined report bits are accepted on input for Linux compatibility. `IN_ONLYDIR` requires a directory, `IN_DONT_FOLLOW` stops before following the last link and `IN_EXCL_UNLINK` suppresses later activity on an unlinked child. `IN_ONESHOT` retires a watch after one match. `inotifyRmWatch(fd, wd)` removes it explicitly. Both paths queue `IN_IGNORED`. Unknown watch numbers return `EINVAL`.

Each [event](https://man7.org/linux/man-pages/man7/inotify.7.html) starts with a signed watch number and unsigned mask, cookie and name length, each 32 bits. The optional direct child name includes its terminator and zero padding to a multiple of 16 bytes. A watch on the subject itself reports no name. `read` and `readv` deliver whole records. If the first record does not fit, the call fails with `EINVAL`. A bad destination preserves the failed record. A caller may receive the successful prefix before the error. Empty nonblocking reads return `EAGAIN`. Blocking reads are interruptible. `FIONREAD` reports queued wire bytes.

The [SDK reader](../../userspace/sdk/notify.zig) owns a nonblocking, close-on-exec queue. `next(null)` waits indefinitely, `next(0)` drains without sleeping and a positive timeout uses a monotonic nanosecond budget. The borrowed name remains valid until the next call. Treat `IN_Q_OVERFLOW` as a request to rescan the underlying state. [`inotify` and `tail`](../guides/io.md#file-notifications-and-log-following) demonstrate filtering and log rotation.

[Suites 241–256](../../userspace/tests/notify.zig) check the SDK, file transfers, FAT32 across boots, both BusyBox builds, command output, file truncation and replacement. [Both musl clients](../../userspace/probes/linux/notify.c) exercise record boundaries, scattered copy failures, epoll, descriptor lifetime, queue pressure, concurrent readers and signal restart.

## File timestamps

The [metadata personality](../../kernel/syscalls/linux/file_metadata.zig) shares one retained target between lookup and the filesystem operation. `stat`, `fstat` and `fstatat` return signed seconds and normalized nanoseconds. [`statx`](https://man7.org/linux/man-pages/man2/statx.2.html) returns a 256-byte record. It reports `STATX_BASIC_STATS` and adds `STATX_BTIME` only for a known birth date. Unsupported extension fields are zero. The reserved request bit and simultaneous force-sync and cache-only flags return `EINVAL`. Local metadata is already in memory. Neither flag forces data writeback.

[`utimensat`](https://man7.org/linux/man-pages/man2/utimensat.2.html) copies and validates both times before mutation. A null pair selects the current instant for both fields. `UTIME_NOW` selects that sample for one field. `UTIME_OMIT` preserves a field. Two omissions succeed without lookup. Other nanosecond values must be in 0…999999999. A null path and zero flags implement `futimens` on an open file. An empty string and `AT_EMPTY_PATH` also select the descriptor. `AT_SYMLINK_NOFOLLOW` selects the link itself. Read-only trees reject updates with `EROFS`. Cater uses a single user identity.

The [SDK](../../userspace/sdk/posix.zig) exposes all three entry points. [`stat` and `touch`](../guides/storage.md#file-timestamps) can exchange values with BusyBox. [Suites 156–163](../../userspace/tests/timestamps.zig) check both [musl builds](../../userspace/probes/linux/file_times.c), failed requests, racing updates, mapped writes, recursive copies and a [FAT32 remount](../subsystems/filesystem.md#file-times).

## Directory descriptors

Open a directory with `O_RDONLY | O_DIRECTORY`. The [SDK](../../userspace/sdk/posix.zig) accepts the resulting descriptor as the base for `openat`, `mkdirat`, `unlinkat`, `fstatat` and either side of `renameat2`. Each absolute path ignores its base. For a relative path, `AT_FDCWD` selects the calling process's working directory. Other bases must be open directories. An invalid descriptor gives `EBADF` and an ordinary file gives `ENOTDIR`.

`fchdir(fd)` pins the directory independently of the descriptor. Closing `fd` leaves the working directory in place. Fork inherits it and exec preserves it. After a directory or ancestor moves, `getcwd` reports the new spelling, and `..` follows the new parent. Each input path fits in 256 bytes including NUL. `getcwd` accepts paths up to 4096 bytes including NUL and returns that byte count. A short caller buffer gives `ERANGE`. Beyond the kernel limit, `getcwd` gives `ENAMETOOLONG` and relative operations remain available.

- `openat` with `O_CREAT | O_EXCL` rejects an existing name with `EEXIST`. An exhausted descriptor table returns `EMFILE` before creation or truncation.
- `fstatat(fd, "", &st, AT_EMPTY_PATH)` inspects the open object, including a regular file. With `AT_FDCWD` it inspects the working directory. `AT_SYMLINK_NOFOLLOW` inspects the final symbolic link itself.
- `unlinkat` accepts zero for files or `AT_REMOVEDIR` for empty directories. Mount roots are protected. The final mutation component must be a name other than `.` or `..`.
- `getdents64` returns aligned records. A buffer too small for the next entry gives `EINVAL`. A failed user copy leaves the cursor unchanged. Duplicates and inherited descriptors share one cursor. `lseek(fd, 0, SEEK_SET)` rewinds it. `SEEK_CUR` reports or adjusts an entry index. Changes to the directory can reorder entries between reads.

The [directory iterator](../../userspace/sdk/directory.zig) validates record lengths, terminators and names before exposing a borrowed name. [File tools](../guides/storage.md#copying-and-comparing-trees) use a bounded walk with a separate iterator in each frame. The kernel only receives individual names below the starting directory.

## Modes and links

The [SDK](../../userspace/sdk/posix.zig) supports `linkat`, `symlinkat`,
`readlinkat`, `fchmod`, `fchmodat` and `faccessat`. The last two use
the flag-bearing Linux calls. The legacy kernel variants ignore the
fourth argument. See the [ext2 example](../guides/storage.md#using-ext2).

- A [hard link](https://man7.org/linux/man-pages/man2/link.2.html) preserves
  the source inode. Directories give `EPERM` and crossing a mount boundary
  gives `EXDEV`. The default links a symbolic inode itself.
  `AT_SYMLINK_FOLLOW` selects its target. Existing names give `EEXIST`.
- A [symbolic link](https://man7.org/linux/man-pages/man2/symlink.2.html)
  may dangle. `readlinkat` returns at most the supplied capacity with no
  terminator. An ordinary create can follow a dangling link. An exclusive
  create fails if the link exists. The path walker follows at most 40 links.
- On `/tmp` and ext volumes, the single guest identity uses the owner permission bits. It
  needs search permission for each directory and write plus search to
  change directory entries. Execute-only files can run. A new open
  checks the requested read and write access. A mode change leaves the
  access of already open descriptions intact. Group, other and special
  bits are stored. They confer no additional privileges.
- Changing the mode of the link itself is unsupported. Directory enumeration
  includes `.` and `..` on ext volumes, including `/tmp`. The SDK iterator skips both. For a sparse
  file `st_blocks` counts allocated data and index blocks in 512-byte units.
  After the last unlink it counts only the data pages retained in memory.

## Moving files

The [SDK](../../userspace/sdk/posix.zig) implements `rename(old, new)` using `renameat2` with `AT_FDCWD` twice and flags zero. `RENAME_NOREPLACE` rejects an existing destination with `EEXIST`. Other flags return `EINVAL`. The [shell examples](../guides/storage.md#moving-and-editing-files) use the same calls.

A successful move retains the source inode, offset and any open views. A closed file or empty directory of the same type can be replaced. A busy destination or mount root returns `EBUSY`, a nonempty directory returns `ENOTEMPTY` and moving a directory inside itself returns `EINVAL`. Moving across mounts returns `EXDEV`. Both `/tmp` and `/data` support moves. All FatFs formats reject an open replacement target. In `/tmp` and on ext volumes an open regular file can be replaced and its old descriptors retain their original contents. Both mounts protect directories held open or used as working directories from removal or replacement.

## File mappings and writeback

Use a readable regular file, a nonzero length, a page-aligned byte offset and exactly one of `MAP_PRIVATE` and `MAP_SHARED`. `MAP_FIXED` is available for private mappings. Overwriting a shared file range fails with `EBUSY`.

- `MAP_PRIVATE` and native `file_as_vmo` make eager snapshots, including pending shared edits. Only the requested private pages are copied. The final partial page is zero-filled. Access to a whole page beyond the snapshot raises `SIGBUS`. A private store stays local and follows copy-on-write across `fork`. Resizing the original leaves a snapshot unchanged.
- `MAP_SHARED` on a FatFs data disk reserves the requested address range. The file interval must fit the 32-bit mapping offset space. Empty files and ranges extending beyond EOF are allowed. The [pager](../architecture/memory-management.md#shared-file-pages) loads pages on first access from either userspace or a kernel user copy. Shared writes require `O_RDWR`. Shared executable views are rejected.

[`mprotect`](https://man7.org/linux/man-pages/man2/mprotect.2.html) checks a page-aligned private range before changing permissions. An unmapped gap returns `ENOMEM`, an invalid mask or alignment returns `EINVAL`, and writable executable pages or shared mappings return `EACCES`. `PROT_NONE` retains the underlying frames and rejects both user instructions and kernel copies. See [private page protections](../architecture/memory-management.md#private-page-protections).

For shared mappings, independent opens, aliases and children share file contents. Descriptor reads see mapped stores. Descriptor writes and appends update resident pages. The mapping pins the file after `close`. Unlinking a mapped file or replacing it as a rename destination returns `EBUSY`.

### Changing the file size

`truncate(path, bytes)` resizes an existing regular file on `/data` or `/tmp`. `ftruncate(fd, bytes)` requires a writable descriptor and preserves its position. A negative length or a read-only descriptor gives `EINVAL`. Sizes exceeding 32 bits give `EFBIG`. Insufficient FAT space or transaction capacity gives `ENOSPC` and leaves the previous size intact. If a conflicting kernel copy still pins an affected page, retry after `EBUSY`.

A successful resize leaves the virtual range in place. Bytes after EOF in the last partial page read as zero initially. Stores there do not extend the file or survive growth. A user instruction touching a page wholly beyond EOF terminates the process with `SIGBUS`. A kernel user copy to or from that page reports `EFAULT`. Growth can make that same address usable again. It exposes zero-filled bytes even after a prior shrink. `O_TRUNC` applies the same rules.

### Residency and writeback

`mincore(address, length, vector)` needs an aligned start, a positive length and one output byte per rounded page. Bit zero reports a present translation in the calling process. A cached page can still require a first fault in another alias or a forked child. A hole returns `ENOMEM`. The [shell probe](../guides/storage.md#resizing-and-probing-files) measures the page count before and after reading one byte.

- `msync(address, length, MS_SYNC)` uses a page-aligned address and a positive length. It rounds the end up, checks coverage and writes only file bytes in the selected pages. Holes return `ENOMEM`. Other flags return `EINVAL`. Private and anonymous ranges require no file writes.
- `fsync` and `fdatasync` both flush the whole file, required metadata and the device cache. Directory sync issues a device barrier. Synchronizing a pipe or console returns `EINVAL`.
- `munmap` writes overlapping shared pages before releasing them. Middle cuts preserve both remaining ranges and their file offsets. A writeback failure keeps the range mapped. A fixed anonymous mapping cannot silently replace a shared file range.
- `execve` flushes before switching images. Exit tries to flush writable views and logs errors. Use explicit sync to observe failures while the caller can still respond.

The shared cache holds at most 64 pages per file and writes modified bytes back before eviction. The [process table of mapped ranges](../../kernel/process/file_mappings.zig) lives above the memory manager and performs disk I/O outside page-table locks. Writeback compares a stable page copy with disk contents. Applications must coordinate concurrent writers and sync calls. See [write ordering and failures](../subsystems/filesystem.md#write-ordering-and-failures) for crash guarantees.

## Descriptor flags and readiness

The [SDK](../../userspace/sdk/posix.zig) exposes [`fcntl`](https://man7.org/linux/man-pages/man2/fcntl.2.html), [`ppoll`](https://man7.org/linux/man-pages/man2/poll.2.html) and a millisecond `poll` wrapper. The kernel uses the [generic Linux syscall numbers](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h). [`echod`](../../userspace/services/echod.zig) shows how a single process can serve multiple clients.

| Operation | Scope and effect |
| --- | --- |
| `F_GETFD`, `F_SETFD` | Inspect or set `FD_CLOEXEC` on just this descriptor. |
| `F_DUPFD`, `F_DUPFD_CLOEXEC` | Allocate the lowest free descriptor at or above the argument. Only the second command sets close-on-exec on the new descriptor. |
| `F_GETLK`, `F_SETLK`, `F_SETLKW` | Query, change or wait for [process record locks](#advisory-locks). |
| `F_OFD_GETLK`, `F_OFD_SETLK`, `F_OFD_SETLKW` | Use the same signed intervals with an open file description as the owner. |
| `F_GETPIPE_SZ`, `F_SETPIPE_SZ` | Inspect or resize a [pipe](#file-and-pipe-transfers) using either end. |
| `F_GETFL`, `F_SETFL` | Read file status flags or change `O_NONBLOCK` on a socket, pipe end, event descriptor or supported character device. Aliases from `dup` and `fork` see the same mode. The access mode stays fixed. The 64-bit ABI accepts the `O_LARGEFILE` bit supplied by musl without changing file behavior. Other mutable flags are unsupported. |

Each `PollFd` occupies eight bytes. Set `fd` and `events` before calling `ppoll(fds, timeout)`. The result counts entries with nonzero `revents`, including duplicate descriptors. The kernel ignores negative numbers, reports `POLLNVAL` for an invalid nonnegative descriptor and writes only `revents`. `POLLERR` and `POLLHUP` are reported even if omitted from `events`.

- `POLLIN` indicates a completed connection on a listener, data or EOF on a stream, or a queued UDP packet of any length. A pipe can report buffered data and a hangup together. Drain the bytes before closing.
- `POLLOUT` indicates write readiness. A TCP send may still be short. Keep the unsent suffix and wait for the next writable result. `POLLRDHUP` requests notification when the stream's read side shuts down.
- Regular files are always ready. The console checks the line discipline's committed input and its current readiness threshold without consuming bytes. Each pipe end reports its own buffer state and peer closure.

A null timeout waits indefinitely. A zero `Timespec` takes one snapshot. Positive timeouts use the monotonic clock and round up to microseconds. The SDK's `poll` accepts a negative millisecond count for an indefinite wait. Up to 64 entries are allowed. An optional eight-byte signal mask replaces the blocked set for the wait. On interruption the signal frame restores the original mask when the handler returns. The kernel [subscribes before sampling](../architecture/concurrency-and-smp.md#io-waits-and-deadlines) and rescans on a matching event or deadline. Each scan reacquires the current file for each descriptor. No driver lock or descriptor reference spans the sleep. A readiness result can become stale if an alias consumes the data first.

Use `cater.native.ioStats(&stats)` around a call to measure the current thread. The 40-byte `IoStats` record has five cumulative `u64` fields. `scans` counts descriptor passes. `sleeps` counts actual I/O parks, including transport waits. `notifications` and `timeouts` count the winning wakeups. `avoided_sleeps` counts a notification or deadline observed just before parking. Other scheduling, timer interrupts and ordinary blocking pipe reads do not contribute. The [mixed echo server](../../userspace/services/muxd.zig) prints the sleep and wake totals at exit.

The [`pselect6` syscall](https://man7.org/linux/man-pages/man2/select.2.html) accepts an exclusive upper bound and separate read, write and exception sets. The SDK's `pselect` and musl's `select` use the same [wait path](../../kernel/syscalls/linux/multiplex.zig) as `ppoll`. The kernel accepts bounds up to 1024 and copies only the necessary 64-bit words. Each selected fd below the bound must be open and below 64 or the call fails with `EBADF`. Empty sets work as timed waits. Readiness counts bits across all sets, so the same fd can count twice. Hangup wakes readers and errors wake both readers and writers. The exception set reports priority data.

The sixth argument points to a mask pointer and an eight-byte mask length. A null mask keeps the caller's current mask. The raw syscall attempts to write back the remaining relative time. The SDK preserves the supplied timespec. Interrupted waits restore the original mask on the signal return path, including when a handler runs.

## Signal descriptors

Block the required signals in each relevant thread before creating a [`signalfd`](https://man7.org/linux/man-pages/man2/signalfd.2.html). A process-directed signal can otherwise reach an unblocked thread. Use `cater.posix.signalfd(-1, &mask, flags)` to create a descriptor. Creation accepts `O_NONBLOCK` and `O_CLOEXEC`. Supplying an existing descriptor replaces its filter across duplicates without changing those flags. The filter excludes `SIGKILL` and `SIGSTOP`.

- `read` and `readv` return whole 128-byte records, up to 128 per call. Only the first record can block. An empty nonblocking read returns `EAGAIN`, a short buffer returns `EINVAL` and writes fail with `EBADF`. A copy fault preserves the undelivered signal. A completed prefix still counts. [`readSignals`](../../userspace/sdk/events.zig) returns a record count or a negative errno.
- Each read checks the current thread's pending queue, then the shared process queue. A duplicate, an inherited descriptor and a descriptor received through `SCM_RIGHTS` all use the reader's queues. An inherited epoll registration stays scoped to the process that added it. Register the descriptor in a new set in the child.
- [`queueSignal`](../../userspace/sdk/posix.zig) uses `rt_sigqueueinfo` or [`rt_tgsigqueueinfo`](https://man7.org/linux/man-pages/man2/rt_sigqueueinfo.2.html) for a process or a particular TID. Cater accepts `SI_QUEUE` and supplies the sender PID. Records expose the integer and pointer representations of the value, or the status for child transitions. Standard signals coalesce. Each queue holds 32 real-time records.

[Timed commands](../guides/processes.md#timed-commands) combine a blocked `SIGCHLD`, a signal descriptor, a monotonic timer and `pselect`. With `--cpu`, the parent binds a POSIX timer to the child's process clock before releasing its exec gate. The grace period still uses a monotonic deadline. The supervisor checks child status before waiting and again before processing an expired timer. The child restores the caller's signal mask and `SIGCHLD` disposition before [PATH lookup and exec](../../userspace/sdk/command.zig). A Cater app can receive the initial environment as an optional second argument to `main`.

Suites 63–69 run [musl probes](../../userspace/probes/linux/signal_files.c) for set conversion, record delivery, competing readers, lifetime, thread selection and signal forwarding. They also exercise SDK descriptor transfer, command output, timeout escalation and exit codes. Run `musl-test` or `dynamic-test` with `--pselect`, `--signalfd`, `--signalfd-life`, `--signalfd-threads` or `--timeout` to repeat individual Linux checks.

## Event descriptors

[Run the diagnostic](../guides/processes.md#event-descriptors) or try `musl-test --eventfd`, `dynamic-test --timerfd`, `musl-test --epoll` and `dynamic-test --epoll-wait`. The [two Linux probes](../../userspace/probes/linux/events.c) exercise the same interfaces. Suites 57–60 cover their behavior. Suites 61–62 cover [SDK](../../userspace/sdk/events.zig) descriptor transfer and the command.

### Counters and timers

- [`eventfd`](https://man7.org/linux/man-pages/man2/eventfd.2.html) initializes a shared 64-bit counter from an unsigned 32-bit value. Write an eight-byte integer to add to it. The all-ones value is invalid. The largest stored value is one less than that. An increment that would exceed the limit waits for credit. Reads take the whole value or one unit with `EFD_SEMAPHORE`. A zero counter blocks a reader.
- [`timerfdCreate`](https://man7.org/linux/man-pages/man2/timerfd_create.2.html) opens a disarmed timer. Use `timerfdSettime` with an `ItimerSpec` holding the interval followed by the first expiration. Zero value disarms it. Zero interval requests one shot. `TFD_TIMER_ABSTIME` selects absolute deadlines. A read returns the accumulated expiration count. `timerfdGettime` reports the remaining time and interval without consuming ticks.
- `CLOCK_REALTIME` uses the [Unix origin](processes.md#wall-clock-and-deadlines). `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` use elapsed time. `TFD_TIMER_CANCEL_ON_SET` is accepted but cannot fire. The 100 Hz scheduler can deliver multiple expirations in one wake. The next deadline stays on the original schedule.
- Both sources accept `O_NONBLOCK` and `O_CLOEXEC`. The former changes blocked operations to `EAGAIN`. Reads require room for at least eight bytes. A failed output copy preserves the record. Use `cater.events.read` for either kind and `cater.events.signal` to increment a counter. Both return zero on success or a negative errno.

### Poll sets

Use `epollCreate1` with zero or `O_CLOEXEC`. Pass [`epollCtl`](https://man7.org/linux/man-pages/man2/epoll_ctl.2.html) a target fd and an `EpollEvent` with event bits and a 64-bit caller token. RISC-V and AArch64 use a 16-byte record with the token at offset eight. The x86-64 record is packed into 12 bytes with the token at offset four. Add, modify or delete a subscription with `EPOLL_CTL_ADD`, `EPOLL_CTL_MOD` or `EPOLL_CTL_DEL`. Deletion ignores the event pointer.

The default delivers level-triggered events. `EPOLLET` reports new activity. Use nonblocking files and drain until `EAGAIN`. `EPOLLONESHOT` disables an interest after a successful delivery. Modify it to rearm it. Errors and hangups are reported even without an explicit request. `POLLRDHUP` requires an explicit request. `ppoll` on the set itself previews readability without consuming events.

[`epollWait`](https://man7.org/linux/man-pages/man2/epoll_wait.2.html) accepts milliseconds. Zero takes a snapshot and negative values wait indefinitely. `epollPwait` adds a temporary signal mask. `epollPwait2` uses a relative timespec or null for an indefinite wait. A successful prefix is returned if a later output record faults. A later call can retrieve the undelivered record.

| Case | Cater behavior |
| --- | --- |
| Descriptor reuse | [Interests](https://man7.org/linux/man-pages/man7/epoll.7.html) track the original number and open description. A duplicate may have its own token. The last reference removes all its interests. |
| Capacity | Each set supports 64 interests. A full set returns `ENOSPC`. Short output buffers rotate through ready slots. |
| Nesting | One outer set can watch inner sets. A self-reference fails with `EINVAL`. Cycles and deeper nesting fail with `ELOOP`. |
| Regular files | Registration fails with `EPERM`. The SDK wait set uses `poll` for redirected regular files. |
| Other flags | Exclusive wake and power management flags are unsupported. |

The [echo servers](../../userspace/services/echo_loop.zig) use `cater.events.WaitSet` with one slot per descriptor. Keep the same slot across waits. Call `remove` before closing or replacing an fd. The caller closes each watched file. Deinitializing the set closes only its own descriptor.
