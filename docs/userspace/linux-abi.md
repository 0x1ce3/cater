# Linux ABI and syscall reference

The [Linux ABI definitions](../../abi/linux/mod.zig) supply record layouts and
call numbers through `cater_abi.posix`. The [Linux dispatcher](../../kernel/syscalls/linux/mod.zig)
implements them. The [SDK wrappers](../../userspace/sdk/posix.zig) preserve the
existing `cater.posix` interface. The ABI root re-exports
[errors](../../abi/linux/errno.zig), [socket records](../../abi/linux/socket.zig),
[futex operations](../../abi/linux/futex.zig), [time layouts](../../abi/linux/time.zig)
and [file metadata](../../abi/linux/file_info.zig) under their established names.

## 5. Dual Coexisting Syscall Personalities (`abi/`, `kernel/syscalls/`)

The HAL prepares the resume address before `personalities.handleUserSyscall`
dispatches a call. On RISC-V it advances `sepc` past `ecall`. On AArch64
`ELR_EL1` already points past `svc #0`. On x86-64 `syscall` saves the
next instruction in `rcx` and flags in `r11`. Both personalities read the same
six arguments from the saved frame using the HAL. The native range starts
at `0xCA7E_0000` on all three targets.

| Architecture | Number | Arguments | Return |
| --- | --- | --- | --- |
| RISC-V 64 | `a7` | `a0` through `a5` | `a0` |
| AArch64 | `x8` | `x0` through `x5` | `x0` |
| x86-64 | `rax` | `rdi`, `rsi`, `rdx`, `r10`, `r8`, `r9` | `rax` |

The Linux `stat` record occupies 128 bytes on RISC-V and Arm and 144 bytes on x86-64. See [event records](files.md) for packed epoll data.

The [ABI module](../../abi/linux/mod.zig) selects open flags, signal action
layout, record sizes and minimum signal stack size at build time. The
[syscall table](../../abi/linux/syscall.zig) uses the guest's Linux numbers
even when tests are compiled for a different host. Numbers in each row
follow the order of the names. `renameat` is absent on RISC-V.

## Linux POSIX personality

| Syscall | RISC-V and Arm | x86-64 | Description |
| :--- | :---: | :---: | :--- |
| `getcwd` / `chdir` / `fchdir` | `17` / `49` / `50` | `79` / `80` / `81` | Query the working directory or change it by path or descriptor |
| `eventfd2` | `19` | `290` | Open an [event counter or semaphore](files.md#event-descriptors) |
| `epoll_create1` / `epoll_ctl` / `epoll_pwait` | `20` / `21` / `22` | `291` / `233` / `281` | Create, change or wait on an interest set |
| `dup` / `dup3` | `23` / `24` | `32` / `292` | Duplicate POSIX file descriptors with optional `O_CLOEXEC` |
| `fcntl` | `25` | `72` | Duplicate descriptors, control close-on-exec and change blocking mode, resize pipes and manage [record locks](files.md#advisory-locks) |
| `inotify_init1` / `inotify_add_watch` / `inotify_rm_watch` | `26` / `27` / `28` | `294` / `254` / `255` | Open a [file notification queue](files.md#file-notifications), add or update a watch, or remove one |
| `ioctl` | `29` | `16` | Read or change the [terminal session, foreground job, line modes and window](terminal.md#terminal-control) or manage [pseudoterminals](terminal.md#pseudoterminals), or read the [hardware clock](processes.md#wall-clock-and-deadlines) |
| `flock` | `32` | `73` | Acquire, convert or release a [whole-file lock](files.md#advisory-locks) |
| `mkdirat` / `unlinkat` | `34` / `35` | `258` / `263` | Create or unlink files and empty directories on writable mounts |
| `symlinkat` / `linkat` | `36` / `37` | `266` / `265` | Create a [symbolic or hard link](files.md#modes-and-links) |
| `faccessat` / `faccessat2` | `48` / `439` | `269` / `439` | Check existence and access relative to a directory |
| `fchmod` / `fchmodat` / `fchmodat2` | `52` / `53` / `452` | `91` / `268` / `452` | Update mode through a descriptor or a path on ext2 |
| `truncate` / `ftruncate` | `45` / `46` | `76` / `77` | Resize a regular file by path or writable descriptor |
| `renameat` | `38` (Arm only) | `264` | Rename with zero flags |
| `renameat2` | `276` | `316` | Move an entry within a writable mount |
| `getrandom` | `278` | `318` | Read [entropy](overview.md#entropy-and-startup-data) into a writable buffer |
| `fsync` / `fdatasync` | `82` / `83` | `74` / `75` | Flush file data and metadata through the block device |
| `msync` | `227` | `26` | Synchronize shared mappings with `MS_SYNC` |
| `mincore` | `232` | `27` | Query page presence in the calling address space |
| `openat` / `close` | `56` / `57` | `257` / `3` | Open VFS `FileObject` into `FdTable` / close descriptor |
| `pipe2` | `59` | `293` | Create connected POSIX anonymous pipe pair |
| `getdents64` | `61` | `217` | Read Linux `linux_dirent64` directory entries |
| `lseek` / `read` / `write` / `readv` / `writev` | `62` / `63` / `64` / `65` / `66` | `8` / `0` / `1` / `19` / `20` | File, pipe, socket and console I/O. Seek by byte on regular files or by entry on directories. |
| `pread64` / `pwrite64` | `67` / `68` | `17` / `18` | Use a supplied regular file offset without changing the file position |
| `preadv` / `pwritev` | `69` / `70` | `295` / `296` | Scatter or gather at a supplied offset |
| `sendfile` | `71` | `40` | Copy a regular file to an output descriptor with an optional input offset |
| `pselect6` / `ppoll` | `72` / `73` | `270` / `271` | Wait on descriptor sets or a poll array with a temporary signal mask |
| `signalfd4` | `74` | `289` | Open or update a [signal descriptor](files.md#signal-descriptors) |
| `vmsplice` / `splice` / `tee` | `75` / `76` / `77` | `278` / `275` / `276` | Move or duplicate a [pipe prefix](files.md#file-and-pipe-transfers) |
| `readlinkat` | `78` | `267` | Inspect an ext2 link or a [procfs link](processes.md#process-inspection) relative to a directory descriptor or by absolute path |
| `fstatat` / `fstat` | `79` / `80` | `262` / `5` | Populate the 128-byte Linux [file record](files.md#file-timestamps) |
| `timerfd_create` / `timerfd_settime` / `timerfd_gettime` | `85` / `86` / `87` | `283` / `286` / `287` | Open, arm, disarm or query a pollable timer |
| `utimensat` | `88` | `280` | [Set file times](files.md#file-timestamps) by path or open descriptor |
| `exit` / `exit_group` | `93` / `94` | `60` / `231` | Terminate one task or the entire thread group |
| `waitid` | `95` | `247` | Inspect or consume [child transitions](processes.md#process-groups-and-child-waits) |
| `set_tid_address` | `96` | `218` | Register the exit-clear address and return the Linux thread ID |
| `futex` | `98` | `202` | Compare, wait, wake, update a second word and requeue aligned words |
| `futex_waitv` | `449` | `449` | [Wait for one of up to 128 words](processes.md#threads-and-futexes) on private or shared mappings |
| `set_robust_list` / `get_robust_list` | `99` / `100` | `273` / `274` | Register or inspect a thread's robust mutex list within its group |
| `nanosleep` | `101` | `35` | Interruptible relative sleep |
| `getitimer` / `setitimer` | `102` / `103` | `36` / `38` | Query and replace [interval timers](processes.md#interval-and-posix-timers) |
| `timer_create` / `timer_gettime` / `timer_getoverrun` / `timer_settime` / `timer_delete` | `107`–`111` | `222` / `224` / `225` / `223` / `226` | Manage [POSIX timers](processes.md#interval-and-posix-timers) |
| `clock_gettime` / `clock_getres` / `clock_nanosleep` | `113`–`115` | `228` / `229` / `230` | Read, query and wait on [Unix](processes.md#wall-clock-and-deadlines), [elapsed and CPU clocks](processes.md#cpu-time-and-resource-usage) |
| `syslog` | `116` | `103` | Read [system logs](files.md#system-logs), set the clear mark and control kernel console thresholds |
| `sched_setparam` / `sched_setscheduler` / `sched_getscheduler` / `sched_getparam` | `118`–`121` | `142` / `144` / `145` / `143` | Manage a task's [scheduling policy and parameters](processes.md#scheduling-and-priority) |
| `sched_setaffinity` / `sched_getaffinity` | `122` / `123` | `203` / `204` | Set or read the [allowed CPUs](processes.md#cpu-affinity) of one live task |
| `sched_yield` | `124` | `24` | Voluntarily yield CPU |
| `sched_get_priority_max` / `sched_get_priority_min` / `sched_rr_get_interval` | `125`–`127` | `146` / `147` / `148` | Query [priority ranges and nominal slices](processes.md#scheduling-and-priority) |
| `kill` / `tkill` / `tgkill` | `129`–`131` | `62` / `200` / `234` | Signal a process, process group or specific thread |
| `sigaltstack` / `rt_sigsuspend` | `132` / `133` | `131` / `130` | Manage the alternate stack or wait with a temporary mask |
| `rt_sigaction` / `rt_sigprocmask` | `134` / `135` | `13` / `14` | Query or update a disposition or the blocked set |
| `rt_sigpending` / `rt_sigtimedwait` | `136` / `137` | `127` / `128` | Query or consume pending signals |
| `rt_sigqueueinfo` / `rt_sigreturn` | `138` / `139` | `129` / `15` | Queue a value or restore a signal frame |
| `setpriority` / `getpriority` | `140` / `141` | `141` / `140` | Change or read [nice values](processes.md#scheduling-and-priority) |
| `times` | `153` | `100` | Elapsed, process and child ticks |
| `setpgid` / `getpgid` / `getsid` / `setsid` | `154`–`157` | `109` / `121` / `124` / `112` | Manage process groups and sessions |
| `uname` | `160` | `63` | Report `Cater 0.2.0` with the selected machine name |
| `getrlimit` / `setrlimit` | `163` / `164` | `97` / `160` | Query or change a [resource limit](processes.md#resource-limits) |
| `getrusage` | `165` | `98` | Measure thread, process or collected child resources |
| `umask` | `166` | `95` | Exchange the process creation mask |
| `getcpu` | `168` | `309` | Query the caller's CPU and NUMA node |
| `gettimeofday` | `169` | `96` | Read [Unix time](processes.md#wall-clock-and-deadlines) and an optional UTC timezone record |
| `getuid` / `geteuid` / `getgid` / `getegid` | `174`–`177` | `102` / `107` / `104` / `108` | Query the single user and group identity |
| `getpid` / `getppid` / `gettid` | `172` / `173` / `178` | `39` / `110` / `186` | Process and thread identifiers |
| `sysinfo` | `179` | `99` | Read [uptime, load averages, task count and RAM](processes.md#system-monitoring) |
| `socket` | `198` | `41` | Create an IPv4 or [local socket](sockets.md#named-local-sockets) with optional nonblocking I/O |
| `socketpair` | `199` | `53` | Create a connected [local socket pair](sockets.md#local-socket-pairs) with optional nonblocking and close-on-exec flags |
| `bind` | `200` | `49` | Reserve an IPv4 port or bind a local name |
| `listen` / `accept` / `accept4` | `201` / `202` / `242` | `50` / `43` / `288` | Queue TCP or local connections and accept a new descriptor |
| `getsockname` / `getpeername` | `204` / `205` | `51` / `52` | Query IPv4 endpoints or counted local addresses |
| `setsockopt` / `getsockopt` | `208` / `209` | `54` / `55` | Manage socket timeouts and credentials or query type, domain, protocol, listener state and pending error |
| `connect` / `shutdown` | `203` / `210` | `42` / `48` | Select a peer or shut down one or both directions |
| `sendto` / `recvfrom` | `206` / `207` | `44` / `45` | Send or receive a connected stream prefix or one record |
| `sendmsg` / `recvmsg` | `211` / `212` | `46` / `47` | Gather or scatter data with UDP metadata or local file descriptors and credentials |
| `recvmmsg` / `sendmmsg` | `243` / `269` | `299` / `307` | Receive or send a batch of socket messages |
| `brk` / `munmap` / `mmap` | `214` / `215` / `222` | `12` / `11` / `9` | Dynamic heap, anonymous & file-backed W^X mappings |
| `mprotect` | `226` | `10` | Change a [private mapping](files.md#file-mappings-and-writeback) under W^X |
| `clone3` | `435` | `435` | [Versioned process and thread creation](processes.md#threads-and-futexes) with stack bounds, TLS and TID fields |
| `clone` / `execve` / `wait4` | `220` / `221` / `260` | `56` / `59` / `61` | CoW `fork`, `vfork`, threads, ELF replacement and reaping with resource records |
| `rt_tgsigqueueinfo` | `240` | `297` | Queue a signal value for a specified thread of a process |
| `prlimit64` | `261` | `302` | Exchange a process's soft and hard limits |
| `sched_setattr` / `sched_getattr` | `274` / `275` | `314` / `315` | Set or read [extended scheduling attributes](processes.md#scheduling-and-priority) |
| `copy_file_range` | `285` | `326` | Copy between regular files with independent optional offsets |
| `preadv2` / `pwritev2` | `286` / `287` | `327` / `328` | Use [positional vectors](processes.md#resource-limits) with a cursor option and write append flags |
| `statx` | `291` | `332` | Read [extended metadata](files.md#file-timestamps) and optional birth time |
| `epoll_pwait2` | `441` | `441` | Wait with a relative timespec and an optional signal mask |

### Additional x86-64 entry points

The [Linux argument decoder](../../abi/linux/call.zig) converts legacy
forms before dispatch. The saved frame keeps the original number and
registers for signal restart. Raw `clone` takes `child_tid` before `tls`
on x86-64. The other two targets pass `tls` first.

| Entry points | x86-64 | Behavior |
| --- | --- | --- |
| `open` / `creat` | `2` / `85` | Open relative to the current directory. `creat` requests write, create and truncate. |
| `stat` / `lstat` / `access` | `4` / `6` / `21` | Query metadata or access by path. `lstat` preserves the final link. |
| `link` / `symlink` / `chmod` | `86` / `88` / `90` | Create links or set a mode relative to the working directory. |
| `mkdir` / `rename` / `unlink` / `rmdir` / `readlink` | `83` / `82` / `87` / `84` / `89` | Use the calling process's current directory. |
| `dup2` / `pipe` | `33` / `22` | Duplicate or create descriptors without flags. Equal descriptors require a valid source. |
| `poll` / `select` | `7` / `23` | Use millisecond or `timeval` timeouts. |
| `epoll_create` / `epoll_wait` | `213` / `232` | Require a positive size on creation. Wait without a signal mask. |
| `eventfd` / `inotify_init` / `signalfd` | `284` / `253` / `282` | Create or update the corresponding descriptor without extra flags. |
| `getpgrp` / `time` | `111` / `201` | Read the caller's process group or the current realtime seconds. |
| `fork` / `vfork` | `57` / `58` | Reuse the existing process and shared-image launch paths. |
| `arch_prctl` | `158` | Set or read the FS base with `ARCH_SET_FS` or `ARCH_GET_FS`. A base outside the user range returns `EPERM`. An invalid output pointer returns `EFAULT`. Other commands return `EINVAL`. |
