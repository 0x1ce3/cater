# Linux syscall reference

## 5. Dual Coexisting Syscall Personalities (`src/abi/`, `src/personalities/`)

The HAL prepares the resume address before `personalities.handleUserSyscall`
dispatches a call. On RISC-V it advances `sepc` past `ecall`. On AArch64
`ELR_EL1` already points past `svc #0`. Both personalities read the same
six arguments from the saved frame using the HAL. The native range starts
at `0xCA7E_0000` on both CPUs.

| Architecture | Number | Arguments | Return |
| --- | --- | --- | --- |
| RISC-V 64 | `a7` | `a0` through `a5` | `a0` |
| AArch64 | `x8` | `x0` through `x5` | `x0` |

The [ABI module](../../src/abi/posix.zig) selects open flags, signal action
layout and minimum signal stack size at build time. AArch64 also supports
`renameat` (38) with the same semantics as `renameat2` with zero flags.

## Linux POSIX personality

| Syscall | Linux ID | Description |
| :--- | :---: | :--- |
| `getcwd` / `chdir` / `fchdir` | `17` / `49` / `50` | Query the working directory or change it by path or descriptor |
| `eventfd2` | `19` | Open an [event counter or semaphore](files.md#event-descriptors) |
| `epoll_create1` / `epoll_ctl` / `epoll_pwait` | `20` / `21` / `22` | Create, change or wait on an interest set |
| `dup` / `dup3` | `23` / `24` | Duplicate POSIX file descriptors with optional `O_CLOEXEC` |
| `fcntl` | `25` | Duplicate descriptors, control close-on-exec and change blocking mode, resize pipes and manage [record locks](files.md#advisory-locks) |
| `inotify_init1` / `inotify_add_watch` / `inotify_rm_watch` | `26` / `27` / `28` | Open a [file notification queue](files.md#file-notifications), add or update a watch, or remove one |
| `ioctl` | `29` | Read or change the [terminal session, foreground job, line modes and window](terminal.md#terminal-control) or manage [pseudoterminals](terminal.md#pseudoterminals), or read the [hardware clock](processes.md#wall-clock-and-deadlines) |
| `flock` | `32` | Acquire, convert or release a [whole-file lock](files.md#advisory-locks) |
| `mkdirat` / `unlinkat` | `34` / `35` | Create or unlink files and empty directories on writable mounts |
| `truncate` / `ftruncate` | `45` / `46` | Resize a regular file by path or writable descriptor |
| `renameat2` | `276` | Move an entry within a writable mount |
| `getrandom` | `278` | Read [entropy](overview.md#entropy-and-startup-data) into a writable buffer |
| `fsync` / `fdatasync` | `82` / `83` | Flush file data and metadata through the block device |
| `msync` | `227` | Synchronize shared mappings with `MS_SYNC` |
| `mincore` | `232` | Query page presence in the calling address space |
| `openat` / `close` | `56` / `57` | Open VFS `FileObject` into `FdTable` / close descriptor |
| `pipe2` | `59` | Create connected POSIX anonymous pipe pair |
| `getdents64` | `61` | Read Linux `linux_dirent64` directory entries |
| `lseek` / `read` / `write` / `readv` / `writev` | `62` / `63` / `64` / `65` / `66` | File, pipe, socket and console I/O. Seek by byte on regular files or by entry on directories. |
| `pread64` / `pwrite64` | `67` / `68` | Use a supplied regular file offset without changing the file position |
| `preadv` / `pwritev` | `69` / `70` | Scatter or gather at a supplied offset |
| `sendfile` | `71` | Copy a regular file to an output descriptor with an optional input offset |
| `pselect6` / `ppoll` | `72` / `73` | Wait on descriptor sets or a poll array with a temporary signal mask |
| `signalfd4` | `74` | Open or update a [signal descriptor](files.md#signal-descriptors) |
| `vmsplice` / `splice` / `tee` | `75` / `76` / `77` | Move or duplicate a [pipe prefix](files.md#file-and-pipe-transfers) |
| `readlinkat` | `78` | Inspect a [procfs link](processes.md#process-inspection) relative to a directory descriptor or by absolute path |
| `fstatat` / `fstat` | `79` / `80` | Populate the 128-byte Linux [file record](files.md#file-timestamps) |
| `timerfd_create` / `timerfd_settime` / `timerfd_gettime` | `85` / `86` / `87` | Open, arm, disarm or query a pollable timer |
| `utimensat` | `88` | [Set file times](files.md#file-timestamps) by path or open descriptor |
| `exit` / `exit_group` | `93` / `94` | Terminate one task or the entire thread group |
| `waitid` | `95` | Inspect or consume [child transitions](processes.md#process-groups-and-child-waits) |
| `set_tid_address` | `96` | Register the exit-clear address and return the Linux thread ID |
| `futex` | `98` | Compare, wait, wake and requeue aligned words |
| `set_robust_list` / `get_robust_list` | `99` / `100` | Register or inspect a thread's robust mutex list within its group |
| `nanosleep` | `101` | Interruptible relative sleep |
| `getitimer` / `setitimer` | `102` / `103` | Query and replace [interval timers](processes.md#interval-and-posix-timers) |
| `timer_create` / `timer_gettime` / `timer_getoverrun` / `timer_settime` / `timer_delete` | `107`–`111` | Manage [POSIX timers](processes.md#interval-and-posix-timers) |
| `clock_gettime` / `clock_getres` / `clock_nanosleep` | `113`–`115` | Read, query and wait on [Unix](processes.md#wall-clock-and-deadlines), [elapsed and CPU clocks](processes.md#cpu-time-and-resource-usage) |
| `syslog` | `116` | Read [system logs](files.md#system-logs), set the clear mark and control kernel console thresholds |
| `sched_setparam` / `sched_setscheduler` / `sched_getscheduler` / `sched_getparam` | `118`–`121` | Manage a task's [scheduling policy and parameters](processes.md#scheduling-and-priority) |
| `sched_setaffinity` / `sched_getaffinity` | `122` / `123` | Set or read the [allowed CPUs](processes.md#cpu-affinity) of one live task |
| `sched_yield` | `124` | Voluntarily yield CPU |
| `sched_get_priority_max` / `sched_get_priority_min` / `sched_rr_get_interval` | `125`–`127` | Query [priority ranges and nominal slices](processes.md#scheduling-and-priority) |
| `kill` / `tkill` / `tgkill` | `129`–`131` | Signal a process, process group or specific thread |
| `sigaltstack` / `rt_sigsuspend` | `132` / `133` | Manage the alternate stack or wait with a temporary mask |
| `rt_sigaction` / `rt_sigprocmask` | `134` / `135` | Query or update a disposition or the blocked set |
| `rt_sigpending` / `rt_sigtimedwait` | `136` / `137` | Query or consume pending signals |
| `rt_sigqueueinfo` / `rt_sigreturn` | `138` / `139` | Queue a value or restore a signal frame |
| `setpriority` / `getpriority` | `140` / `141` | Change or read [nice values](processes.md#scheduling-and-priority) |
| `times` | `153` | Elapsed, process and child ticks |
| `setpgid` / `getpgid` / `getsid` / `setsid` | `154`–`157` | Manage process groups and sessions |
| `uname` | `160` | Report `Cater 0.2.0` with the selected machine name |
| `getrlimit` / `setrlimit` | `163` / `164` | Query or change a [resource limit](processes.md#resource-limits) |
| `getrusage` | `165` | Measure thread, process or collected child resources |
| `umask` | `166` | Exchange the process creation mask |
| `getcpu` | `168` | Query the caller's CPU and NUMA node |
| `gettimeofday` | `169` | Read [Unix time](processes.md#wall-clock-and-deadlines) and an optional UTC timezone record |
| `getuid` / `geteuid` / `getgid` / `getegid` | `174`–`177` | Query the single user and group identity |
| `getpid` / `getppid` / `gettid` | `172` / `173` / `178` | Process and thread identifiers |
| `sysinfo` | `179` | Read [uptime, load averages, task count and RAM](processes.md#system-monitoring) |
| `socket` | `198` | Create an IPv4 or [local socket](sockets.md#named-local-sockets) with optional nonblocking I/O |
| `socketpair` | `199` | Create a connected [local socket pair](sockets.md#local-socket-pairs) with optional nonblocking and close-on-exec flags |
| `bind` | `200` | Reserve an IPv4 port or bind a local name |
| `listen` / `accept` / `accept4` | `201` / `202` / `242` | Queue TCP or local connections and accept a new descriptor |
| `getsockname` / `getpeername` | `204` / `205` | Query IPv4 endpoints or counted local addresses |
| `setsockopt` / `getsockopt` | `208` / `209` | Manage socket timeouts and credentials or query type, domain, protocol, listener state and pending error |
| `connect` / `shutdown` | `203` / `210` | Select a peer or shut down one or both directions |
| `sendto` / `recvfrom` | `206` / `207` | Send or receive a connected stream prefix or one record |
| `sendmsg` / `recvmsg` | `211` / `212` | Gather or scatter data with UDP metadata or local file descriptors and credentials |
| `recvmmsg` / `sendmmsg` | `243` / `269` | Receive or send a batch of socket messages |
| `brk` / `munmap` / `mmap` | `214` / `215` / `222` | Dynamic heap, anonymous & file-backed W^X mappings |
| `mprotect` | `226` | Change a [private mapping](files.md#file-mappings-and-writeback) under W^X |
| `clone` / `execve` / `wait4` | `220` / `221` / `260` | CoW `fork`, `vfork`, threads, ELF replacement and reaping with resource records |
| `rt_tgsigqueueinfo` | `240` | Queue a signal value for a specified thread of a process |
| `prlimit64` | `261` | Exchange a process's soft and hard limits |
| `sched_setattr` / `sched_getattr` | `274` / `275` | Set or read [extended scheduling attributes](processes.md#scheduling-and-priority) |
| `copy_file_range` | `285` | Copy between regular files with independent optional offsets |
| `preadv2` / `pwritev2` | `286` / `287` | Use [positional vectors](processes.md#resource-limits) with a cursor option and write append flags |
| `statx` | `291` | Read [extended metadata](files.md#file-timestamps) and optional birth time |
| `epoll_pwait2` | `441` | Wait with a relative timespec and an optional signal mask |
