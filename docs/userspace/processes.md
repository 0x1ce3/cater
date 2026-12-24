# Threads, processes and resource limits

## Threads and futexes

A [process](../../kernel/process/process.zig) owns the address space, file mappings, descriptor and capability tables, working directory, creation mask, signal dispositions and child list. Each [task](../../kernel/process/table.zig) has a TID, kernel stack, user register state, signal mask, alternate stack, directed queue, robust-list head and clear-on-exit word. Up to 64 tasks can run or wait in one group. The scheduler assigns new threads in round-robin order across [allowed CPUs](#cpu-affinity). `getcpu` returns the current logical CPU and node zero.

- The [Linux clone interface](https://man7.org/linux/man-pages/man2/clone.2.html) accepts the shared VM, filesystem, descriptor, signal-handler and thread-group flags together. The HAL installs the supplied stack and optional TLS pointer. TID stores complete before the new thread enters user mode. Unsupported sharing combinations return `EINVAL`.
- A fork from a worker creates one child thread with its own PID, the caller's mask and an independent copy-on-write address space. A successful exec stops the other tasks and waits for the [last context switches](../architecture/concurrency-and-smp.md#thread-lifetime). The surviving thread takes the process ID. Failed image validation leaves the group intact.
- `exit` leaves the group running until its last thread exits. `exit_group` and unhandled fatal signals interrupt sibling waits. The parent receives one wait status. `set_tid_address` installs a 32-bit word for an exit-time zero store and wake. Exec discards that pointer.

The [futex queues](../../kernel/process/futex.zig) support [compare and wait](https://man7.org/linux/man-pages/man2/FUTEX_WAIT.2const.html), bounded wakes, [bitsets](https://man7.org/linux/man-pages/man2/FUTEX_WAIT_BITSET.2const.html) and [conditional or unconditional requeue](https://man7.org/linux/man-pages/man2/FUTEX_CMP_REQUEUE.2const.html). Ordinary waits use relative time. Bitset waits use absolute monotonic deadlines by default. `FUTEX_CLOCK_REALTIME` selects an absolute [Unix deadline](#wall-clock-and-deadlines). Check the word again after waking. Mismatches return `EAGAIN`, expiry returns `ETIMEDOUT` and invalid alignment or a zero bitset returns `EINVAL`. The kernel handles non-PI [robust lists](https://man7.org/linux/man-pages/man2/set_robust_list.2.html) on exit and exec, examining at most 2048 links plus the pending entry. Priority inheritance remains unsupported.

[Wake operations](https://man7.org/linux/man-pages/man2/FUTEX_WAKE_OP.2const.html)
atomically set, add, OR, clear or XOR bits on a second writable word.
The signed comparison uses the old value. The kernel wakes the first
queue and, on a match, the second under the same lock. Both addresses
can refer to the same word. Unknown operations return `ENOSYS`.

[Linux vector waits](https://docs.kernel.org/userspace-api/futex2.html)
use `futex_waitv`. Supply one to 128 `FutexWait` records to
[`cater.posix.futexWaitVector`](../../userspace/sdk/posix.zig). Each record
names a 32-bit aligned word, the expected value and `FUTEX_32` with
an optional private flag. Different entries may use different sharing
modes. Use zero for all reserved fields and syscall flags. The optional
deadline is absolute on `CLOCK_MONOTONIC` or `CLOCK_REALTIME`.

A successful return is the zero-based index of a woken entry. Requeue
keeps its original index. A wake that reaches multiple words in the
same group completes the group once. A mismatch, copy fault, timeout
or interrupt removes every previously registered word. A completed wake
takes precedence over a later registration error. Recheck shared state
before acting on the result.

The [clone3 record](https://man7.org/linux/man-pages/man2/clone.2.html)
starts at 64 bytes. Shorter than version 0 returns `EINVAL`. Unknown
trailing bytes must be zero and the maximum size is one page. The
separate stack base and size convert to the top used by `clone`.
Both process creation paths support parent and child TID stores, child
clear-on-exit and clearing caught dispositions in a new process.
With `CLONE_SETTLS` the HAL installs the child's TLS pointer even when
the process inherits the original stack. The parent keeps its TLS base.
A fork writes the child TID into the private image. Unsupported resources
include PID descriptors, explicit namespace TIDs and cgroup placement.

The [SDK](../../userspace/sdk/thread.zig) exposes `cater.Thread.start` and `join` for one owner. Keep the thread object and its argument at stable addresses until join completes. The worker returns a machine word. Its 64 KiB stack has a 4 KiB inaccessible guard. Freestanding workers use explicit arguments. The musl runtime supplies TLS to its own pthreads. Try the [shell commands](../guides/linux.md#threads) or inspect the [synchronization](../../userspace/probes/linux/threads.c), [futex](../../userspace/probes/linux/futex.c) and [lifecycle](../../userspace/probes/linux/lifecycle.c) checks.

## CPU affinity

The [Linux affinity calls](https://man7.org/linux/man-pages/man2/sched_setaffinity.2.html) address one live TID. Zero selects the caller. The initial task gets all online CPUs. A pthread, a fork or vfork child and a native spawn inherit the creating thread's effective mask. Exec preserves it. Cater has one user identity and up to 64 logical CPUs. No public TID names a kernel thread.

- `sched_setaffinity` takes a nonempty byte buffer. It zero-extends short masks, reads at most eight bytes and keeps the online subset. An empty effective set returns `EINVAL` and leaves the old mask intact.
- `sched_getaffinity` needs at least eight bytes and a multiple of eight. The raw call writes one 64-bit word and returns eight. The musl wrapper clears the rest of a larger `cpu_set_t`. Invalid buffers return `EFAULT` and missing tasks return `ESRCH`.
- A self update takes effect before the next user instruction. A remote update publishes the mask and requests a [handoff](../architecture/concurrency-and-smp.md#cpu-migration) if necessary. The call can finish before the other thread moves. A blocked task keeps its deadline, wait queue or stopped state.
- The [SDK](../../userspace/sdk/posix.zig) exposes `getAffinity` and `setAffinity`. [`native.threads(pid, records)`](../../userspace/sdk/native.zig) takes one thread group snapshot, up to 64 records of 64 bytes. Zero selects the current PID. Each row includes PID, TID, owning CPU, scheduler state, policy, nice value, reset flag, mask, completed moves, user and system microseconds, and voluntary and involuntary switches. A zombie has no live members. A reaped PID returns `ESRCH`.

[`taskset` and `ps -L`](../guides/processes.md#cpu-affinity) use the same calls. As in [taskset(1)](https://man7.org/linux/man-pages/man1/taskset.1.html), `-c` enables CPU lists and `-p` operates on an existing task. `-a` visits a snapshot of the PID's threads. Concurrent exits can yield partial success. Kernel scheduling stays per CPU, with no work stealing or hotplug.

Suites 105–110 cover the [SDK and commands](../../userspace/tests/affinity.zig), the static BusyBox applet and both [musl probes](../../userspace/probes/linux/affinity.c). Run `--affinity`, `--migrate`, `--remote-affinity` or `--affinity-race` on a four-hart guest with the full mask. Concurrent tests follow directed CPU timers, floating-point state, TLS, waiting readers and clocks sampled while two controllers update one TID.

## Scheduling and priority

The [Linux scheduling interface](https://man7.org/linux/man-pages/man7/sched.7.html) addresses one live TID. Zero means the caller. Cater implements `SCHED_OTHER`, `SCHED_BATCH` and `SCHED_IDLE` with static priority zero. A [per-CPU scheduler](../architecture/concurrency-and-smp.md#weighted-scheduling) accounts actual service. `sched_rr_get_interval` reports the nominal slice, 10–50 ms. FIFO and round-robin policies report priority ranges of 1–99. Invalid priorities give `EINVAL`. Valid FIFO, RR or deadline admission requests give `EPERM`.

[`getpriority` and `setpriority`](https://man7.org/linux/man-pages/man2/getpriority.2.html) select one thread, a process group or a real UID. Zero selects the caller, its group or its UID. UID 0 is the only user. A group query reports the lowest nice value. A group update changes eligible members and returns `EACCES` if any target denies a boost. The kernel clamps requests to −20 through 19 and returns `20 - nice` on a raw query. The [SDK](../../userspace/sdk/posix.zig) converts this back to a signed value through the output parameter of `getPriority`. A missing target gives `ESRCH`.

The [target's limit](#resource-limits) must allow a lower nice value or a move out of idle. Policy calls report `EPERM` on denial. Fork, new threads and native launch inherit policy and nice from the creating thread. The sticky `SCHED_RESET_ON_FORK` flag clears on the child and resets a negative nice value to zero. Exec preserves all settings. The new `policy`, `nice` and `reset_on_fork` fields occupy previously reserved bytes in each 64-byte native thread snapshot.

[`sched_getattr` and `sched_setattr`](https://man7.org/linux/man-pages/man2/sched_setattr.2.html) exchange a 56-byte [record](../../abi/linux/mod.zig). A 48-byte prefix is supported, including a zero input size for the setter. Larger records up to 4096 bytes require a zero extension on input. An invalid setter size or nonzero extension gives `E2BIG` and writes back 56 if possible. The getter clears the requested extension. Reset on fork, keep policy and keep parameters are supported. Unknown flags give `EINVAL`. Custom time slices give `EOPNOTSUPP`. Utilization clamps, privileged boosts and real-time scheduling remain open.

Suites 111–116 cover [SDK and command behavior](../../userspace/tests/scheduling.zig), BusyBox and [both musl builds](../../userspace/probes/linux/scheduling.c). Run `--sched`, `--sched-attr`, `--sched-life`, `--priority`, `--sched-threads` and `--sched-shares` with default settings. [`--sched-stats`](../guides/processes.md#scheduling-and-priority) prints two longer samples using thread CPU clocks. The controller on CPU 0 swaps the nice values of two continuously runnable workers on CPU 2. Neither worker yields or calls into the kernel during measurement.

## Process launch

Musl implements [`vfork`](https://man7.org/linux/man-pages/man2/vfork.2.html) and its spawn operations with `clone(CLONE_VM | CLONE_VFORK | SIGCHLD, stack, ...)`. The child gets a PID, descriptor table, handles, working directory reference and signal state of its own. It shares the parent's [process image](../../kernel/process/image.zig) and file mappings. The caller waits for a successful exec or final exit. Sibling threads can keep running. A failed exec returns its error to the child, which still has to exec or exit. Only a successful replacement detaches the child from the borrowed image.

A nonzero raw `clone` stack requires writable space below its top and 16-byte alignment on RISC-V and Arm. On x86-64, musl places a word on the new stack before `clone`, so the supplied pointer may be eight-byte aligned. Program entry after `execve` remains 16-byte aligned on every target. Use `execve` or `_exit` immediately in a `vfork` child. Code that needs setup should use `posix_spawn`. The [launch checks](../../userspace/probes/linux/launch.c) exercise file actions, a changed directory, process groups, a signal mask, PATH lookup, execution failure, automatic reaping, shared file writeback and termination of the creator. Arbitrary combinations of shared resources remain unsupported.

## Wall clock and deadlines

On Q35 the [CMOS driver](../../kernel/drivers/system/cmos.zig) samples the
calendar outside an update and uses the FADT century register when present.
The first sample waits for a second boundary so the second-resolution RTC
can anchor the microsecond boot epoch. The ACPI PM timer calibrates the
monotonic counter independently.

On AArch64 the boot CPU uses an enabled [PL031](../../kernel/drivers/system/pl031.zig) or the [live firmware adapter](../architecture/boot-and-hal.md#boot-targets) when EDK2 owns the device.

On RISC-V the boot CPU maps an enabled [Goldfish clock](../../kernel/drivers/system/goldfish_rtc.zig) using the device tree. Reading the low register latches the high word. The [RTC service](../../kernel/drivers/system/clock.zig) serializes these reads. It releases its lock before calendar conversion and usercopy. The low and high words form a single nanosecond count as in [QEMU's device](https://github.com/qemu/qemu/blob/master/hw/rtc/goldfish_rtc.c).

The [clock origin](../../kernel/core/epoch.zig) subtracts elapsed microseconds from the first usable sample. The fallback is Limine's whole-second boot timestamp, which can be stale. If neither is available the origin is zero. The origin stays constant after bootstrap. `CLOCK_REALTIME`, [`gettimeofday`](https://man7.org/linux/man-pages/man2/gettimeofday.2.html), `/proc/stat` and UDP timestamps use this origin. The optional legacy timezone record is zeroed. `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` use elapsed time. Cater has no suspend accounting or system clock adjustment.

- Absolute [sleeps](https://man7.org/linux/man-pages/man2/clock_nanosleep.2.html) and futex bitset waits on the Unix clock subtract the origin and treat past dates as due. Relative waits use elapsed time.
- Absolute [POSIX timers](https://man7.org/linux/man-pages/man2/timer_settime.2.html) and [timer descriptors](https://man7.org/linux/man-pages/man2/timerfd_create.2.html) keep their original nanosecond deadline for overrun counts. Only the wake deadline is translated and rounded up to a scheduler microsecond. A nonzero time before boot can expire immediately. A zero initial value disarms.
- On hardware-backed boots, `/dev/rtc` and `/dev/rtc0` implement [`RTC_RD_TIME`](https://man7.org/linux/man-pages/man4/rtc.4.html). Request numbers use their low 32 bits. The [record](../../abi/linux/mod.zig) follows the [Linux RTC calendar](https://github.com/torvalds/linux/blob/master/drivers/rtc/lib.c) with a zero-based month and a one-based day of year. Alarm and write requests are unsupported.
- [`cater.datetime`](../../userspace/sdk/datetime.zig) parses and formats UTC years 1 through 9999, including negative Unix seconds. [`date`](../guides/monitoring.md#wall-clock) uses the system clock by default and samples the hardware with `--rtc`. The [clock probes](../../userspace/probes/linux/clock.c) cover both musl runtimes. Suites 150–155 also exercise the SDK, the installed commands and both BusyBox builds.

## CPU time and resource usage

The [clock interface](https://man7.org/linux/man-pages/man2/clock_gettime.2.html) reads [Unix and elapsed time](#wall-clock-and-deadlines) and scheduled CPU time at one-microsecond resolution. `CLOCK_PROCESS_CPUTIME_ID` sums the calling process's live and retired tasks. `CLOCK_THREAD_CPUTIME_ID` measures the caller alone. The negative IDs used by `clock_getcpuclockid` and `pthread_getcpuclockid` select visible process leaders or threads in the caller's group. Dynamic virtual clocks count user time, while profiling and scheduling clocks count both modes. Stale IDs give `EINVAL`. `clock_getres` accepts a null destination.

[`getrusage`](https://man7.org/linux/man-pages/man2/getrusage.2.html) accepts `RUSAGE_SELF`, `RUSAGE_THREAD` and `RUSAGE_CHILDREN`. [`times`](https://man7.org/linux/man-pages/man2/times.2.html) returns elapsed ticks since boot and optionally writes process and child ticks. Both `AT_CLKTCK` and the conversion use 100 ticks per second.

| Field | Cater measurement |
| --- | --- |
| `ru_utime` and `ru_stime` | User and kernel intervals while scheduled. A process retains its totals through exec. |
| `ru_maxrss` | Peak resident user page mappings in KiB, shared by the process's threads. Separate virtual aliases each count once. Child totals retain the largest peak. |
| `ru_minflt` and `ru_majflt` | Resolved user traps. A file page fetched from storage is major. Cached pages and CoW are minor. Kernel copies and eager mappings are excluded. |
| `ru_nvcsw` and `ru_nivcsw` | Actual switches while blocked and while runnable, respectively. Yielding to another runnable task counts in the latter group. |

Other fields are zero. The fourth argument of `wait4` and fifth argument of the raw `waitid` syscall accept the [Linux record](../../abi/linux/usage.zig). Stop, resume and `WNOWAIT` can return a snapshot. A `WNOHANG` miss leaves the usage buffer alone. Only the winning final wait charges the parent. The result includes descendants the child collected. `SIGCHLD` carries the child's own user and kernel ticks in signal and descriptor records.

Suites 80–85 cover both [musl runtimes](../../userspace/probes/linux/usage.c), SDK waits, concurrent collection, memory peaks through exec, [command timing](../guides/processes.md#cpu-time-and-resource-usage) and launch behavior. Suite 35 distinguishes disk misses from alias hits over two boots.

## Interval and POSIX timers

The [interval calls](https://man7.org/linux/man-pages/man2/setitimer.2.html) exchange a pair of timevals. A zero initial value or a null replacement disarms the timer. The SDK's `alarm` shares the real timer and rounds the previous remainder up to seconds.

| Selector | Clock | Signal |
| --- | --- | --- |
| `ITIMER_REAL` | Elapsed time | `SIGALRM` |
| `ITIMER_VIRTUAL` | User time across all threads | `SIGVTALRM` |
| `ITIMER_PROF` | User and kernel time across all threads | `SIGPROF` |

Each process can [create](https://man7.org/linux/man-pages/man2/timer_create.2.html) 16 POSIX timers. An exhausted table returns `EAGAIN`. Timers support the elapsed and CPU clocks above, including dynamic IDs. A fixed thread clock binds to the creator. A default event requests `SIGALRM` with the timer ID as its value. `SIGEV_NONE` allows queries without notification, `SIGEV_SIGNAL` targets the group and `SIGEV_THREAD_ID` targets one live member. Musl implements `SIGEV_THREAD` callbacks using a helper thread. A departing thread disables timers bound to its clock or TID. They remain deletable.

`timer_settime` accepts a relative or `TIMER_ABSTIME` initial value and a relative period. A past absolute deadline is serviced immediately. Scheduled notifications use a 100 Hz tick. Phase is preserved across missed periods. Standard signals coalesce. A pending `SI_TIMER` record carries a value, timer ID and [overrun count](https://man7.org/linux/man-pages/man2/timer_getoverrun.2.html) capped at `INT_MAX`. A handler, signal wait or successful `signalfd` read updates `timer_getoverrun`. Deletion withdraws pending records for that ID. Fork starts with no timers. Successful exec keeps the interval timers and removes POSIX timers and their queued notifications.

[CPU sleeps](https://man7.org/linux/man-pages/man2/clock_nanosleep.2.html) can wait for another thread or a process. A thread cannot sleep on its own thread clock (`EINVAL`). A process sleep needs other running threads to advance its clock. An interrupted relative wait reports remaining CPU time. See [timed commands](../guides/processes.md#timed-commands) for CPU budgets.

Suites 86–91 exercise [the SDK and commands](../../userspace/tests/timers.zig) and [both Linux probes](../../userspace/probes/linux/timers.c). Use `--itimer`, `--timers`, `--cpu-timers`, `--timer-life` and `--cpu-sleep` to repeat the libc checks.

## Resource limits

The [limit table](../../kernel/process/limits.zig) belongs to the process. Threads share it. Fork and vfork copy the soft and hard limits, and exec preserves them. `getrlimit`, `setrlimit` and `prlimit64` use two 64-bit values. All bits set means unlimited. A PID of zero selects the caller. A thread ID selects its process. In Cater's single-user model a process may read any visible pair and change its own limits or a live direct child's. See the [Linux interface](https://man7.org/linux/man-pages/man2/getrlimit.2.html) and [command examples](../guides/processes.md#resource-limits).

A soft limit above the hard limit gives `EINVAL`. Raising the hard limit gives `EPERM`. `prlimit64` reads the replacement first, exchanges both values together and returns the previous pair. An invalid result pointer gives `EFAULT` after the exchange. Lowering a ceiling leaves existing resources intact.

| Resource | Enforcement |
| --- | --- |
| `NICE` | The soft limit starts at zero and the hard limit at 20. A boost to nice N needs at least `20 - N`. Leaving idle also requires permission for the old nice value. See [scheduling](#scheduling-and-priority). |
| `NOFILE` | The next descriptor number must be below the soft limit, initially 64. Duplicates, pipe ends, sockets and received descriptors share this rule. A new [local socket](https://man7.org/linux/man-pages/man7/unix.7.html) descriptor transfer fails with `ETOOMANYREFS` if the shared user's outstanding count already exceeds the sender's limit. Peeking leaves the references in flight. |
| `FSIZE` | Regular file writes, append, positional I/O, `sendfile`, `copy_file_range`, `splice` and growth by truncation use a byte ceiling. A crossing write can return a short count. Starting at the ceiling or growing beyond it by truncation gives `EFBIG` and `SIGXFSZ`. Shortening a file is allowed. |
| `CPU` | The 100 Hz timer checks CPU seconds across all threads. The soft limit delivers `SIGXCPU`, repeated once per additional consumed second. The hard limit delivers `SIGKILL` and takes precedence. Child clocks start from zero. |
| `NPROC` | The shared real UID accounts for live tasks, creations in progress and unreaped leaders. A new process or thread can fail with `EAGAIN`. |
| `SIGPENDING` | The shared real UID accounts for queued real-time signals and POSIX timer reservations. A pending timer signal consumes its existing reservation. Standard signals coalesce. Exhaustion gives `EAGAIN`. |

The last four limits in this table start unlimited. Three additional [memory limits](#memory-limits) control mapping growth and program launch. Fixed entries report unlimited for `RSS` and `RTTIME` and zero for `CORE`, `MEMLOCK`, `LOCKS`, `MSGQUEUE` and `RTPRIO`. Changing a fixed pair within its ceiling gives `EOPNOTSUPP`. Independent kernel capacities still apply.

The [vector operations](https://man7.org/linux/man-pages/man2/pwritev2.2.html) take up to 64 entries. Positional I/O leaves the cursor alone. The v2 calls accept an offset of -1 to use the cursor. `pwritev2` accepts `RWF_APPEND` or `RWF_NOAPPEND` to override the open description for one call. A regular file write gathers up to one page before locking the file. Larger requests can interleave between pages. The filesystem selects EOF and checks the ceiling under the same lock for each append.

Suites 92–98 cover [the SDK, prlimit and BusyBox](../../userspace/tests/limits.zig) and [both Linux runtimes](../../userspace/probes/linux/limits.c). Run `--limits`, `--fd-limits`, `--file-limits`, `--task-limits`, `--cpu-limits` and `--vector-files` to repeat the Linux checks. `--rights` also checks the in-flight count.

## Memory limits

`RLIMIT_AS` and `RLIMIT_DATA` start unlimited. `RLIMIT_STACK` starts at 64 KiB with a 1 MiB hard limit. The [Linux resource interface](https://man7.org/linux/man-pages/man2/getrlimit.2.html) takes bytes. Cater accounts for [whole pages](../architecture/memory-management.md#mapping-budgets) and checks only increases in each category.

| Limit | What counts |
| --- | --- |
| `AS` | All mapped user addresses, including program and interpreter segments, the signal trampoline, initial stack, heap, protection guards, VMOs and reserved file ranges. Unmapped holes cost nothing. |
| `DATA` | Writable private segments, heap pages, writable private mappings and thread stacks allocated as ordinary writable memory. The initial stack, shared VMOs and shared mappings have separate treatment. |
| `STACK` | The initial stack of the next successful exec or native spawn. Cater reserves this many bytes rounded down to whole pages. The stack does not grow on demand. Changing the limit keeps the running stack intact. |

Over-budget `mmap` and `mprotect` calls return `ENOMEM`. A failed `brk` expansion returns the previous break. A failed fixed replacement preserves the original mappings. `fork` copies existing ranges even if a ceiling has been lowered. Each image owns its later changes. A `vfork` child uses its own limits against the shared address space until it replaces that image or exits.

Exec constructs a new image with its own accounting. Mapping failures return `ENOMEM`. A stack smaller than a page, or one unable to hold the startup strings, vectors and auxiliary data, returns `E2BIG`. The old image, sibling threads and close-on-exec descriptors survive a failed load. An application that needs more stack after startup can fault with `SIGSEGV`. Choose a larger stack **before** launching it.

The [SDK](../../userspace/sdk/native.zig) call `processMemory(pid, result)` returns five unsigned 64-bit byte counts in `ProcessMemory`. PID zero means the caller. Mapped, resident, private data and initial stack counts describe one image. Resident counts include shared pages once per mapping. Peak residency spans exec and matches the units of `ru_maxrss` after conversion to KiB. Zombies report only their peak. A missing PID returns `ESRCH`. [`ps -m`](../guides/processes.md#memory-limits) prints KiB and displays a dash if the task disappears after the process list was read.

Suites 99–104 check [native observations and launch](../../userspace/tests/memory.zig), [Linux mapping limits](../../userspace/probes/linux/memory.c) and both BusyBox shells. Run `--vm-limits`, `--vm-files`, `--vm-race` or `--vm-exec` with either musl probe. The file check needs a writable `/data` volume. The protection and stack checks intentionally fault a disposable child.

## System monitoring

[`cater.monitor`](../../userspace/sdk/monitor.zig) exposes machine totals and online CPU rows. The [native ABI](../../abi/native/monitor.zig) uses byte and microsecond counters. The older `sys_info` call retains its original 48-byte layout. `system_stats` writes a 160-byte header, then up to 64 rows of 72 bytes each. A zero capacity does not access the row pointer. A short request still receives full totals. A bad destination returns `EFAULT` and an earlier copy may already have completed.

The [read-only system records](../../kernel/fs/procfs/system.zig) use the same [measurement sources](../architecture/concurrency-and-smp.md#system-accounting). Each open holds one immutable record, so a reader can split a line across calls or seek back after the workload changes.

| Path | Units and scope |
| --- | --- |
| [`/proc/stat`](https://man7.org/linux/man-pages/man5/proc_stat.5.html) | Aggregate and per-CPU rows in 100 Hz ticks. User, positive-nice user, kernel and idle time are disjoint. The aggregate converts summed microseconds to ticks once. `intr` counts timer, software and external entries. `ctxt` counts actual switches, `processes` counts new non-idle tasks including kernel workers, and `procs_running` includes ready and running tasks. |
| [`/proc/uptime`](https://man7.org/linux/man-pages/man5/proc_uptime.5.html) | Elapsed seconds followed by idle seconds summed over CPUs. The second value can exceed the first. |
| [`/proc/loadavg`](https://man7.org/linux/man-pages/man5/proc_loadavg.5.html) | One, five and fifteen minute averages, current runnable and live task counts, and the highest published user TID. The scheduler has no separate uninterruptible disk-wait state. Linux `sysinfo.loads` uses a scale of 65,536 per task. |
| [`/proc/meminfo`](https://man7.org/linux/man-pages/man5/proc_meminfo.5.html) | KiB of managed RAM, free pages, FatFs mapping cache and active slab pages. `MemAvailable` conservatively reports immediately free frames. The cache counts each resident slot once across shared aliases. Slab excludes direct large allocations. |
| `/proc/interrupts` | Per-CPU counts for timer interrupts, IPIs and external trap entries, followed by a claim count for each [external source](../subsystems/drivers.md#interrupt-routing) and its registered devices. Several devices can share one source. |
| `/proc/cpuinfo` and `/proc/version` | Logical CPU numbers, hardware IDs, machine name, counter frequency and kernel release. The counter frequency is separate from the processor clock speed. |

`btime` is the Unix origin rounded down to whole seconds. IRQ duration, I/O wait, steal and guest times are not separately tracked. The counts for occupied file slots exclude anonymous memory and boot archive payloads. CPU rows are sampled in turn. Two opens can straddle an accounting update, and a task can migrate between CPU reads.

[`top`](../../userspace/apps/monitoring/top.zig) uses process clock deltas relative to elapsed time. Its `live` state covers sleeping and runnable processes. A multithreaded process can exceed 100% while each CPU row sums to 100% over a nonempty interval. Reports match previous measurements by PID or CPU ID. [`vmstat`](../../userspace/apps/monitoring/vmstat.zig) uses the measured interval for interrupt and switch rates, including time spent printing. Its first row covers time since boot. Memory reported by [`free`](../../userspace/apps/monitoring/free.zig) includes cached and slab memory within used bytes.

Suites 142–149 exercise [Linux readers](../../userspace/probes/linux/monitor.c), four pinned workers, load decay inputs, allocation pressure, file-cache reuse and eviction, task churn, [native copy boundaries](../../userspace/tests/monitor.zig) and both BusyBox builds. The [serial host test](../../tools/qemu/terminal_script.zig) changes the live `top` display and exits before the session recorder starts.

## Process inspection

The read-only [procfs mount](../subsystems/filesystem.md#2-mount-topology--filesystems) lists one directory per published PID. `self` resolves to the caller's PID. `thread-self` resolves to its `PID/task/TID` directory. Each live thread appears under `task`, including the leader. A numeric nonleader TID also works directly under `/proc` but stays out of the root listing. See the [thread directory conventions](https://man7.org/linux/man-pages/man5/proc_pid_task.5.html).

| Path relative to a process or task | Contents |
| --- | --- |
| `comm` and `cmdline` | A 15-byte name with control characters replaced and a final newline, or the original NUL-terminated argument strings including empty arguments. Fork inherits the image. Only a successful exec replaces it. Later edits to the user stack do not change this copy. |
| `stat` and `statm` | [52 fields](https://man7.org/linux/man-pages/man5/proc_pid_stat.5.html) with CPU and start times in 100 Hz ticks, virtual size in bytes and RSS in pages. `statm` uses pages throughout. Unmeasured counters, addresses, text and shared RSS fields are zero. Parse numeric fields after the final closing parenthesis. |
| `status` and `limits` | Identity, state, process group, session, task count, memory, signals, CPU mask and switch counts. `limits` gives soft and hard values for the [implemented resources](#resource-limits). |
| `cwd` and `exe` | Links to the working directory and executable. `AT_EXECFN` preserves the path used to invoke a program, which may itself have been a link. |
| `fd/N` and `fdinfo/N` | A [link to an open object](https://man7.org/linux/man-pages/man5/proc_pid_fd.5.html) and a [record](https://man7.org/linux/man-pages/man5/proc_pid_fdinfo.5.html) with byte position, octal flags including `O_CLOEXEC`, and inode. Pipes and sockets include the inode in their labels. Event descriptors identify their kind. |

A process record totals group CPU time. A task record uses the thread's own runtime, mask, placement and start time. Memory and descriptors belong to the process. An open file holds stable bytes for short reads, `pread64` and seeks. Path metadata advertises size zero until open. Directory numbers are captured at open and each subsequent path lookup checks the live object. Reopen to refresh. Separate opens can observe different instants. A zombie retains final statistics and an empty argument list until reaped. Its `cwd` and `exe` are unavailable.

[`cater.procfs`](../../userspace/sdk/procfs.zig) detects incomplete files and links. [`pfiles`](../../userspace/apps/monitoring/pfiles.zig) checks the inode after a verbose lookup and retries changes. A close and reopen of the same inode can still race this display. An unlinked file without a reverse path can have valid descriptor metadata and no printable path. Reopening a regular file through `fd/N` starts a fresh cursor. Anonymous streams, sockets and event objects reject reopen with `ENXIO`. Reopening a terminal invokes its device open rules, including slave locking and exclusive mode.

All processes share one user identity. Arguments and open files are visible to peers. There are no environment, full memory map, namespace or writable control files. Linux [`sysinfo`](https://man7.org/linux/man-pages/man2/sysinfo.2.html) reports uptime rounded up to seconds, live tasks and managed and free RAM in bytes. The [system statistics](#system-monitoring) also supply load averages. Swap and untracked memory classes read zero.

Suites 134–141 run [both musl builds](../../userspace/probes/linux/procfs.c), [SDK and command checks](../../userspace/tests/procfs.zig), and both BusyBox builds. They cover retained snapshots, failed and successful exec, concurrent replacement, thread exit, `ps`, `lsof`, `pidof`, `pgrep`, `pstree` and `readlink`.

## Process groups and child waits

Try [`ps`, `setsid` and `timeout -g`](../guides/terminal.md#process-groups-and-sessions). A process group identifies a job. Several jobs can share a session. Threads of one process share both IDs. The initial process leads its own group and session. A fork or Cater native spawn inherits both IDs. Exec preserves them.

- [`setpgid`](https://man7.org/linux/man-pages/man2/setpgid.2.html) moves the caller or its direct child to an existing group in the same session. A zero target selects the caller. A zero group selects the target's PID. A parent can move a forked child up to its first successful exec. It gets `EACCES` afterward. A native spawn starts with an image and already passed that boundary. A session leader cannot change groups.
- [`setsid`](https://man7.org/linux/man-pages/man2/setsid.2.html) starts a new session and group using the caller's PID. It returns `EPERM` if a group already has that ID. Use `getsid` and `getpgid` with zero for the caller or a positive process or live thread ID.
- [`kill`](https://man7.org/linux/man-pages/man2/kill.2.html) accepts a positive PID, zero for the current group, a number below -1 for a named group, or -1 for a broadcast excluding PID 1 and the caller. Cater has a single user identity. Signal zero probes existence. One successful target suffices. The SDK's `killpg` accepts zero or group IDs above one to avoid accidentally broadcasting. The default action of a fatal signal is blocked for PID 1.
- A stopped group that loses its last outside parent in the same session receives `SIGHUP` and then `SIGCONT`. Reparenting to PID 1 does not restore that relationship. A default terminal stop signal is ignored in an orphaned group. `SIGSTOP` still stops it.
- [`wait4` and `waitid`](https://man7.org/linux/man-pages/man2/wait.2.html) consider only children. For `wait4`, zero selects the caller's group as of syscall entry, numbers below -1 select a named group, -1 selects any child and a positive PID names one child. `waitid` accepts `P_PID`, `P_PGID` or `P_ALL` and requires at least one of `WEXITED`, `WSTOPPED` and `WCONTINUED`. `WNOWAIT` leaves the event for a later call. With `WNOHANG`, an eligible child without a matching transition returns a zeroed record. No eligible children gives `ECHILD`. The optional [resource record](#cpu-time-and-resource-usage) is available on either wait. PID descriptors remain unsupported.

The [native process list](../../abi/native/mod.zig) reports up to 64 running, stopped and unreaped processes. Each 52-byte record holds four IDs, a thread count, a state, a name length and a zero-padded 32-byte executable basename. The [viewer](../../userspace/apps/process/ps.zig) sorts by PID and replaces terminal controls in names. The snapshot omits command arguments and environment strings.

Suites 70–75 exercise membership, orphaning, group delivery, concurrent waits, diagnostics and grouped deadlines. Repeat the [Linux probes](../../userspace/probes/linux/processes.c) using `musl-test` or `dynamic-test` with `--groups`, `--waitid` or `--job-signals`.

## Signal delivery

Each process has a [signal state](../../kernel/process/signals.zig) protected by the process table lock. Signals 1–31 coalesce, retaining the first sender. Signals 32–64 share 32 entries per queue. `SIGKILL` has priority, followed by directed signals and then process signals. Each queue orders eligible numbers lowest first and keeps FIFO order within a number. A full queue returns `EAGAIN`. Positive PID and TID targeting, signal zero probes and `SI_QUEUE` application values work. A process-directed signal selects one unmasked member. `tkill` and `tgkill` target one TID and the latter checks group membership. See [interval timers](#interval-and-posix-timers) for signal sources. Core dumps remain open.

- A fork copies dispositions, the mask and the alternate stack. The pending set starts empty. A successful exec keeps ignored dispositions, pending signals and the mask, resets caught handlers and disables the alternate stack.
- The [return hook](../../kernel/process/signal_return.zig) runs after syscalls, resolved user faults and interrupts from U-mode. An unhandled synchronous exception terminates the faulting process. A handler receives the signal number, `siginfo_t` and a [RISC-V](../../kernel/hal/arch/riscv64/signal.zig), [AArch64](../../kernel/hal/arch/aarch64/signal.zig) or [x86-64](../../kernel/hal/arch/x86_64/signal.zig) context. The frame base is 16-byte aligned. The x86-64 handler sees a return address at entry and preserves the interrupted program’s 128-byte red zone. The frame includes the user PC, integer registers, floating-point state and saved mask. Signal return rebuilds privileged status from constants. An inaccessible or malformed return frame terminates the caller with `SIGSEGV`.
- `SA_ONSTACK`, `SA_SIGINFO`, `SA_NODEFER`, `SA_RESETHAND`, `SA_RESTART`, `SA_NOCLDSTOP` and `SA_NOCLDWAIT` are supported. A signal handler normally blocks its own signal and all signals in its action mask. The alternate stack must hold at least 2048 bytes on RISC-V and x86-64 or 6144 bytes on AArch64. Its active range cannot be replaced during a handler.
- `wait4` accepts `WNOHANG`, `WUNTRACED` and `WCONTINUED`. An explicit `SIG_IGN` for `SIGCHLD` or `SA_NOCLDWAIT` sends exited children to the kernel reaper. With the default disposition the parent still collects status. `SIGSTOP` and `SIGCONT` suspend and resume user execution.
- An eligible signal interrupts pipe, console and channel I/O, socket waits, futexes, poll, sleep or child waits. `SA_RESTART` can replay a read, write, accept, single-message transfer, untimed futex wait or child wait with no committed result. Timed socket receives, poll and sleep return `EINTR`. Relative sleeps report the remaining time. Partial writes return their byte count. A broken write can deliver `SIGPIPE` alongside `EPIPE`. `MSG_NOSIGNAL` suppresses that notification on sends.

See the [Linux signal overview](https://man7.org/linux/man-pages/man7/signal.7.html) and [RISC-V context definition](https://github.com/torvalds/linux/blob/master/arch/riscv/include/uapi/asm/ucontext.h) for the upstream interfaces.

---

## Service supervision

On a normal boot [init](../../userspace/init/main.zig) binds the abstract local
sequenced-packet socket `cater.init` before it forks any children. The
[client](../../userspace/init/svc.zig) checks the peer PID. This is a single-user
system. Every local process can request changes. The socket carries one
request and one reply per connection. PID 1 rejects truncated messages
and ancillary file descriptors. Four nonblocking client slots expire
after two seconds. The [SDK](../../userspace/sdk/service.zig) checks the peer and rejects incomplete
replies. A wait command uses a single five-second monotonic deadline across
requests. Pending replies release the client slot between polls.

PID 1 blocks SIGCHLD and polls its signal descriptor alongside the
listener, live clients and the nearest restart or stop deadline. It
drains waitable children after coalesced notifications and also reaps
orphans. The shell has a separate restart path that reclaims the console.
The console shell exits with status 100 for `poweroff`. PID 1 then
closes the controller, cancels restarts, stops supervised groups and
reaps their leaders before platform shutdown.

The [manager](../../userspace/init/manager.zig) parses a complete
[configuration](../guides/services.md) into owned records and checks
space for retiring children. Applying a file stages it on the data
volume, syncs the file and renames it before changing the live table.
Reloading reads the persistent file directly. A failed parse leaves
the live table unchanged. An invalid boot file leaves the shell available.

The plan resolves names before replacing any group. A bounded traversal
orders prerequisites before dependents and rejects cycles. PID 1 visits
that order on each child exit, request or deadline. Blocked services have
no polling deadline. A lost prerequisite requests an orderly stop with
a pending restart. An explicit stop cancels that request.

With `notify` the child environment includes `CATER_NOTIFY=NAME`.
PID 1 compares the sending socket peer's session ID against the current
service leader PID before accepting readiness. A three-second startup
deadline bounds failures, including a service that never connects.
`svc enable` and `svc disable` compare the current file with the loaded
bytes before publishing a mode change. Avoid concurrent external writers
during publication.

Matching names with unchanged commands and notification settings retain their process and restart
history. Changing the command retires its old process before starting
the replacement according to its startup mode. Changing to manual
stops the running group. Removing an entry cancels all pending starts.
A stop sends SIGTERM to the group and escalates to SIGKILL after one
second. After reaping a leader, PID 1 also removes surviving members
of that group. Processes that create their own sessions can escape
group cleanup. Run foreground programs and avoid daemon mode.
