[English](README.md) | [简体中文](README.zh-CN.md)

# Cater Kernel

Cater is a 64-bit operating system kernel written in Zig 0.17.1. It runs on RISC-V 64 in supervisor mode on QEMU’s `virt` machine. After boot, `/bin/init` starts an interactive shell.

[Roadmap](docs/roadmap.md) · [Current capabilities](docs/roadmap.md#current-capabilities) · [Open work](docs/roadmap.md#open-work)

## Features

- The **preemptive scheduler** runs across four harts by default. User programs can use a subset of the Linux RISC-V syscall ABI or the native Cater API for capability handles, shared memory and channel IPC.
- The **virtual filesystem** provides a read-only boot archive at `/`, temporary storage at `/tmp`, devices at `/dev`, process and system statistics at `/proc` and a separate FAT32 disk at `/data`.
- The **userspace** image includes `init`, `sh`, `ls`, `cp`, `cmp`, `find`, `cat`, `mmap`, `truncate`, `echo`, `ping`, `netinfo`, `netstat`, `nslookup`, `httpget`, `echod`, `muxd`, `tcp`, `udp`, `udpechod`, `lspci`, `irqstat`, `threads`, `fdcat`, `events`, `timeout`, `time`, `date`, `touch`, `stat`, `prlimit`, `taskset`, `nice`, `renice`, `chrt`, `tty`, `script`, `scriptreplay`, `ps`, `pfiles`, `top`, `free`, `uptime`, `vmstat`, `setsid` and `utest`. The shell supports pipelines, output redirection, `cd`, `pwd`, `mkdir`, `rmdir`, `rm`, `mv`, `sync` and `sysinfo`.
- A **buddy allocator** manages physical frames and a slab allocator backs the kernel heap. Each process has its own page tables with copy-on-write support, W^X mappings and user copies that keep `SUM=0`.
- **Limine** supplies boot information. The kernel discovers the UART, interrupt controllers, PCIe host and VirtIO-MMIO devices through the device tree and uses Flanterm for framebuffer output. The HAL isolates CPU-specific code.

## Prerequisites

- **Zig** `0.17.1`
- **QEMU** (`qemu-system-riscv64`) with user-mode networking and EDK2 RISC-V 64 UEFI firmware (`edk2-riscv64-code.fd` / `RISCV_VIRT_CODE.fd`)
- **Git**

On Ubuntu 26.04, CI installs the emulator, UEFI firmware and Bochs display ROM with `sudo apt-get install qemu-system-riscv qemu-efi-riscv64 seabios`.

## Quick Start

```sh
# 1. Install local Git pre-commit formatting hook
zig build setup-hooks

# 2. Verify code formatting and run native host unit tests
zig build fmt-check
zig build test

# 3. Build kernel ELF, 58 U-mode programs, musl loader, two shared libraries, initrd.tar & 64 MiB GPT/FAT32 UEFI image
zig build

# 4. Run 8 kernel and 272 userspace suites twice on 4 harts to check storage, networking and Linux programs
zig build test-qemu

# 5. Launch interactive QEMU booting PID 1 /bin/init -> interactive /bin/sh
zig build run
```

> `tools/qemu_runner.zig` automatically searches standard Windows (`C:\Program Files\qemu\share\`) and Linux (`/usr/share/qemu-efi-riscv64/`, `/usr/share/qemu/`) EDK2 paths. Override with `-Dfw-code=<path>` and `-Dfw-vars=<path>` if installed elsewhere.

The default initrd omits debug information from the Cater apps. Use `zig build -Duser-symbols=timeout` to keep it for one named app. The kernel's debug settings and runtime safety checks are independent of this option.

After builds and QEMU stop, use `zig build prune -- --dry-run` to preview obsolete files and `zig build prune` to remove them. Under `.zig-cache/o` the tool keeps at least the two newest copies per image, initrd, kernel, app and host tool. This includes Zig's `configurer` and the `prune` tool. Both `test` and `root` executable names reserve as many copies as there are test roots. The running cleaner and compiler outputs still referenced by Zig's manifests are protected. A discarded program takes only its matching objects and debug files with it. Obsolete archives lose their matching run manifests so Zig can rebuild them. The installed image, interactive disk and downloaded dependencies stay in place.

## Static Linux programs

Run these commands in the Cater shell after `zig build run`. The first prints `musl-test passed`. The pipeline and the final read should both print `hello Cater`.

```sh
musl-test
busybox echo hello Cater | busybox cat
busybox echo hello Cater > /tmp/message
busybox cp /tmp/message /data/message
busybox ls -1 /data
busybox cat /data/message
```

Run `musl-test --signals` to check signal handlers, process control and interrupted I/O. The following BusyBox script prints `caught` followed by `hello Cater`. The outer Cater shell passes the quoted script as a single argument.

```sh
busybox sh -c "trap 'echo caught' USR1; kill -USR1 $$; /bin/echo hello Cater | /bin/cat"
```

The image includes a [musl C program](user/linux/musl_test.c) and the pinned RISC-V 64 BusyBox 1.37.0 musl executable. Zig builds the probe and extracts BusyBox without Docker or a separate cross compiler. Plain `cp`, `cat` and `ls` still select the Cater tools. See [Linux compatibility](docs/userspace-and-syscalls.md#static-linux-programs) for the tested subset, dependency details and limitations.

## Dynamic Linux programs

Run these commands in the Cater shell to check shared libraries and try Alpine's dynamically linked BusyBox.

```sh
dynamic-test
/lib/ld-musl-riscv64.so.1 --list /bin/dynamic-test
/usr/bin/busybox sh -c 'echo dynamic | /bin/cat'
```

The first line prints `musl dynamic linking passed`. The loader lists `libcounter.so` and `libc.so`. The test also opens `libplugin.so` at runtime. The last command prints `dynamic`. The short name `busybox` still runs the static build in `/bin`. See [dynamic loading](docs/userspace-and-syscalls.md#dynamic-linux-programs) for the tested ABI and limits.

## Threads

Start `zig build run` and try these commands in the guest.

```sh
threads 8
musl-test --threads
dynamic-test --threads
musl-test --futex
dynamic-test --lifecycle
```

[`threads`](user/apps/threads.zig) starts 1–16 workers with the [Cater SDK](user/lib/thread.zig). It prints the process ID, each thread ID, its CPU and its affinity mask. On the default four-hart machine the last line reads `Joined 8 workers on 4 CPUs`.

Both Linux probes accept `--threads`, `--futex` and `--lifecycle`. The last check deliberately faults a child after another thread makes the page read-only. A warning for that child followed by `musl lifecycle passed` is expected. With a writable data disk, `musl-test --thread-mappings` checks concurrent page faults and writeback through a temporary file on `/data`. See [thread and futex support](docs/userspace-and-syscalls.md#threads-and-futexes) for limits.

## Scheduling and priority

Use [`nice`](user/apps/nice.zig) to start a command at a lower CPU share, [`renice`](user/apps/renice.zig) to set an absolute value on a live thread, and [`chrt`](user/apps/chrt.zig) to inspect or select a policy. Try these on a four-hart guest.

```sh
nice
nice -n 5 chrt -p 0
taskset 2 nice -n 5 chrt -bR 0 ps -L -t -p 0
prlimit --nice=20: nice -n 8 nice -n -8 nice
musl-test --sched-stats
```

The third command runs on CPU 1 and shows `BATCH*` with `+5`. The star marks reset on fork. The fourth permits its child to restore nice 0. The last pins two busy workers to CPU 2, swaps their priorities and prints each thread's measured CPU time. With nice 0 and 5, expect about three to one over several seconds.

For an existing task, replace `TID` in `renice 6 -p TID` or `chrt -bp 0 TID`. Use `chrt -ap PID` to inspect a whole process. The [scheduler](docs/userspace-and-syscalls.md#scheduling-and-priority) supports normal, batch and idle work. Raising priority or leaving idle requires a sufficient nice limit. Real-time and deadline admission are unavailable.

## CPU affinity

Use [`taskset`](user/apps/taskset.zig) to choose where a command and its workers can run. On the default four-hart guest, the first command reports `0-3`. Hexadecimal mask `2` selects CPU 1. The third command distributes eight workers across CPUs 0 and 2.

```sh
taskset -pc 0
taskset 2 threads 4
taskset -c 0,2 threads 8
ps -L -t
musl-test --migrate
dynamic-test --remote-affinity
```

`ps -L` shows the thread ID, CPU, effective hexadecimal mask, migration count, policy, nice value and state. Add `-t` for CPU milliseconds. To change a live thread, use `taskset -pc 1,3 TID` with the number from `ps -L`. Use `-apc` with a PID for every thread in a process snapshot. The command reports failures per TID and keeps successful changes. Zero selects the command itself.

A blocked thread keeps its current wait and moves before it returns to userspace. The CPU column can temporarily fall outside a new mask. [CPU placement](docs/userspace-and-syscalls.md#cpu-affinity) is per thread. The scheduler has no automatic load balancing or CPU hotplug.

## Event descriptors

Use [`events`](user/apps/events.zig) to measure timer delivery and the cost of waking a worker and receiving its reply. In the guest, run

```sh
events
events 10 5
musl-test --epoll
dynamic-test --epoll-wait
```

The first argument sets the number of samples and the second sets the period in milliseconds. Both accept 1–1000. The defaults are 5 samples and 100 ms. Each line shows the number of elapsed intervals, the delay since the latest deadline and the round trip through two eventfds. Times are in microseconds. The `missed` total counts extra expirations combined into reads. Host load and console output can affect the results.

The [SDK](docs/userspace-and-syscalls.md#event-descriptors) also supports one-shot timers, event counters and epoll. The default `echod` and `muxd` loops use the same wait set.

## Timed commands

Use `timeout` for elapsed time or `timeout --cpu` for CPU time. The sleeping command below finishes normally. The shell loop runs until it spends its CPU budget.

```sh
echo hello | timeout 2s cat
timeout -v -k 200ms 100ms busybox sleep 5
time -v timeout --cpu 100ms busybox sleep 0.35
timeout -v --cpu 50ms busybox sh -c 'while :; do :; done'
musl-test --itimer
dynamic-test --cpu-timers
musl-test --signalfd
dynamic-test --timeout
```

[`timeout`](user/apps/timeout.zig) accepts seconds by default or a duration ending in `ms`, `s`, `m` or `h`. Zero disables the deadline. On expiration it sends `TERM` (override with `-s`), waits one second (override with `-k`) and sends `KILL` if needed. It forwards `HUP`, `INT` and `TERM` to its direct child by default. Use `-g` to target a new process group, including workers left in it when the leader exits during the grace period. It returns 124 on timeout. Use `--preserve-status` for the child's status, including 128 plus the signal number on termination. Errors in the supervisor, execution failures and missing commands return 125, 126 and 127 respectively.

With `--cpu` a [process timer](docs/userspace-and-syscalls.md#interval-and-posix-timers) measures user and kernel time across all threads in the direct child. Separate child processes have their own clocks. Sleeping or waiting for input can take arbitrarily long. The `-g` option expands the signal recipients while keeping the same CPU clock. The `-k` grace period always uses elapsed time.

## CPU time and resource usage

Use [`time`](user/apps/time.zig) to compare elapsed seconds (`real`) with CPU seconds spent in userspace (`user`) and the kernel (`sys`). A sleeping command can run for a full second while using very little CPU. Parallel threads can use more than one CPU second per elapsed second.

```text
time -p busybox sleep 1
time -v threads 8
ps -t -s 0
busybox time -v echo sample
musl-test --cpu-clocks
dynamic-test --child-usage
musl-test --vfork
dynamic-test --spawn
```

`time` writes its report to stderr, so pipelines still carry the command's output. The default and `-p` print six fractional digits. `-v` adds CPU percentage, peak resident memory in KiB, page faults, context switches and the exit code. The report includes descendants collected by the command. An interrupted command returns 128 plus its signal number. The launch error codes match [`timeout`](#timed-commands).

Use `ps -t` for each process's accumulated CPU milliseconds. A dash means the clock could no longer be read. Both BusyBox builds support `time`. See [Linux resource records](docs/userspace-and-syscalls.md#cpu-time-and-resource-usage) for the measured counters and [process launch](docs/userspace-and-syscalls.md#process-launch) for the supported spawn operations.

## Resource limits

[`prlimit`](user/apps/prlimit.zig) prints the resource name, soft limit and hard limit. Use `-p PID` to inspect an existing process or supply a command to run it with new limits. The shell keeps its original limits.

```sh
prlimit
prlimit -p 1 --nofile
prlimit --nofile=8: --fsize=4096 -- prlimit --nofile --fsize
prlimit --nofile=7: busybox sh -c 'ulimit -n'
time -v prlimit --cpu=1:2 busybox sh -c 'while :; do :; done'
musl-test --limits
dynamic-test --file-limits
```

A single value sets both limits. In `8:` the hard limit stays unchanged. `:20` changes only the hard limit. `unlimited` is valid when the hard limit permits it. A process can lower its hard limit permanently. `nofile` limits new descriptor numbers, `fsize` limits file growth in bytes and `cpu` counts CPU seconds across the process's threads. `nproc` and `sigpending` limit new tasks and signal reservations for the shared user. See [resource accounting](docs/userspace-and-syscalls.md#resource-limits) for fixed entries and errors.

## Memory limits

`ps -m` shows virtual size, resident memory, private writable data, the initial stack and peak residency in KiB. Add `-t` for CPU time. `-p 0` selects the running `ps` process.

```sh
ps -m
ps -t -m -p 0
prlimit --stack=131072: ps -m -p 0
prlimit --as=16777216: --data=4194304: --stack=131072: busybox sh -c 'ulimit -s; ulimit -d; ulimit -v'
musl-test --vm-limits
dynamic-test --vm-race
```

The third command starts `ps` with a 128 KiB stack. The BusyBox shell prints `128`, `4096` and `16384` in KiB. The launcher accepts **bytes**. `--as` limits all mapped ranges, including sparse file reservations. `--data` limits writable private data, including heap and thread mappings. `--stack` sizes the next program's initial stack. It defaults to 64 KiB and can grow to 1 MiB at launch. A running program keeps its existing stack. See [memory limits and launch errors](docs/userspace-and-syscalls.md#memory-limits) for details.

## Wall clock

```sh
date
date -u +%FT%T.%NZ
date --rtc
date -d @0 -I
date -d 2000-02-29 +%s
busybox hwclock -ru
busybox grep btime /proc/stat
```

[`date`](user/apps/date.zig) reads UTC. Use `-d` to convert Unix seconds with an optional fraction or a calendar date such as `2024-02-29T12:00:00Z`. `-I` prints the date only. `date --help` lists supported formats. `--rtc` samples hardware directly.

The [system clock](docs/userspace-and-syscalls.md#wall-clock-and-deadlines) starts from the device tree RTC. Without one, Cater uses the firmware date when available. Firmware can supply a stale date. With neither source the Unix clock starts at zero. The clock is read-only. Elapsed time, timeouts and CPU counters are independent of the date.

Use `zig build run -Dclock=firmware` to omit hardware or `-Dclock=uptime` to omit both sources. Hardware clock nodes are absent in those modes. `test-qemu` sets the virtual RTC to a leap day on both boots. Interactive runs use the host's current date by default.

## System monitoring

Try these commands in the Cater shell.

```sh
uptime
free -h
vmstat 250ms 4
top -b1n2 -d 250ms -l 6
top -m -p 1
cat /proc/interrupts
dynamic-test --system-cpu
busybox top -bn1
```

[`top`](user/apps/top.zig) takes two samples before drawing the first screen. In a foreground terminal, type `1` to toggle per-CPU rows, `m` to sort by resident memory, `p` to sort by CPU or `q` to quit. Press Enter after each command. `-p 0` selects the monitor itself. `-b` and redirected output default to a single report. Use `-n` to request more. The process column treats one busy CPU as 100%, so a multithreaded program may exceed 100%. A dash means a reading was unavailable or there was no previous sample.

[`uptime`](user/apps/uptime.zig) reports elapsed time and load averages over 1, 5 and 15 minutes. [`free`](user/apps/free.zig) accepts `-b` for bytes, `-k` for KiB, `-m` for MiB and `-h` for scaled units. Used memory includes the cache and slab columns. [`vmstat`](user/apps/vmstat.zig) prints rates since boot followed by interval rates. The count includes that first row. A delay alone repeats until interrupted. Both monitors accept fractional seconds and explicit `ms` or `s` suffixes.

The [monitor SDK](user/lib/monitor.zig), [system files](docs/userspace-and-syscalls.md#system-monitoring) and Linux `sysinfo` share measurements. The workload above starts four pinned workers. Two run at a positive nice level. Compare the user and nice columns of `/proc/stat` before and after it runs.

## Process inspection

Run these commands in Cater. PID 1 is the interactive init process.

```sh
ls /proc
cat /proc/1/status
ls /proc/1/task
pfiles -v 1
pfiles -v | cat
busybox ps -T -o pid,ppid,etime,comm,args
busybox lsof
busybox readlink /proc/self/exe
```

[`pfiles`](user/apps/pfiles.zig) lists open files by descriptor. Without a PID, or with `0`, it inspects itself. The pipeline shows a pipe on fd 1. Use `-v` for the offset in bytes, octal flags and inode number. The viewer escapes control characters and reports a missing or changing target as `[unavailable]`.

[Procfs](docs/userspace-and-syscalls.md#process-inspection) resolves `self` and `thread-self` for the calling program. The last command prints `/bin/busybox`. Open a record again to refresh it. `cmdline` contains the original NUL-separated arguments and can include secrets. Every process in this single-user system can inspect them.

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

[`ps`](user/apps/ps.zig) shows the PID, parent, process group, session, thread count, state and command. Filter by PID with `-p`, group with `-g` or session with `-s`. Zero selects the corresponding ID of `ps`. A running process can be waiting for input. A zombie has exited and still has a status for its parent.

[`setsid`](user/apps/setsid.zig) starts a new session. It forks if the caller leads a group or if you pass `-f`. With `-w` it waits for a forked command and returns its status. In the final example the shell receives `TERM` and the remaining worker receives `KILL` after the grace period. Workers that start a separate session leave the monitored group. See [process groups and child waits](docs/userspace-and-syscalls.md#process-groups-and-child-waits) for the SDK and Linux interfaces.

## Pseudoterminals

Run these from the Cater shell. [`tty -v`](user/apps/tty.zig) displays the terminal attached to standard input, its window size and controlling session. `tty -s` returns success for a terminal without printing anything. `tty -a` takes a snapshot of the console and allocated pairs.

```sh
tty -v
busybox script -q -c 'tty -a' /tmp/session
cat /tmp/session
tty -a
musl-test --pty-session
dynamic-test --pty-pressure
```

During the recording, the inventory shows both `/dev/console` and `/dev/pts/0` on an otherwise idle guest. The two rows have different session and foreground group IDs. The numbered row disappears after the last close. `OPEN` counts separate slave opens. `IN` and `OUT` count readable input and queued output bytes.

Cater supports [16 pseudoterminal pairs](docs/userspace-and-syscalls.md#pseudoterminals), each with independent line editing, signals, read timers and flow control. `/bin/sh -c` uses the bundled BusyBox ash for shell scripts. Running `sh` interactively starts the Cater shell.

## Recording a terminal session

Run [`script`](user/apps/script.zig) with no command to open a Cater shell on a new terminal. Type `exit` to finish. By default the output goes to `/tmp/typescript`. Choose paths under `/data` to keep the recording after reboot.

```sh
script -qet /tmp/demo.tim /tmp/demo.out -- tty -v
scriptreplay --check /tmp/demo.tim /tmp/demo.out
scriptreplay -d 2 -m 1 /tmp/demo.tim /tmp/demo.out
script -qat /tmp/demo.tim /tmp/demo.out -c 'echo done'
busybox scriptreplay /tmp/demo.tim /tmp/demo.out 4
```

The first command records a nested terminal's settings. [`scriptreplay --check`](user/apps/scriptreplay.zig) verifies the timing table and byte count without displaying the recording. The third command plays at twice the speed with at most one second between blocks. Use `-m0` to skip waits. The last two commands append to the same recording and play it with the static BusyBox applet.

`script -q` hides notices. Add `-e` to return the command's status or `-f` to sync after each block. The log includes terminal echo and control sequences. Keep recordings private and replay only trusted files. See [session behavior and file format](docs/userspace-and-syscalls.md#recording-and-playback).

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

A final unquoted `&` starts an external command or pipeline in the background. The [shell](user/apps/shell_jobs.zig) tracks 16 jobs with up to eight commands each. `fg` and `bg` default to the most recently launched active job. `wait` without arguments waits for each job to finish or stop. Interrupting `wait` leaves those jobs intact. `kill` accepts a positive PID or a job number prefixed with `%`. It sends `TERM` unless you specify a signal.

**Backspace** deletes a character, **Ctrl+W** erases a word, **Ctrl+U** clears the line and **Ctrl+V** quotes the next byte. The shell accepts up to 256 bytes per command line. A stopped application gets its [terminal modes](docs/userspace-and-syscalls.md#terminal-control) back on `fg`. The shell restores its own settings after an interrupt. Use `timeout -g 30 cat` to set a deadline or `time -v cat` to measure the session.

## Local sockets

A process can pass an open file to another process. Try this in the guest.

```sh
fdcat -v /etc/motd
fdcat /bin/fdcat > /tmp/copy
cmp /bin/fdcat /tmp/copy
musl-test --local
dynamic-test --rights
dynamic-test --local-life
```

`fdcat` forks first. The parent opens the file, sends one descriptor over a local sequenced-packet socket and closes its copy. The child verifies the sender's identity and writes the file to standard output. With `-v`, look for the two process IDs, the received descriptor and the byte count on standard error. A successful `cmp` prints nothing.

Two separate programs can meet at a [named local socket](docs/userspace-and-syscalls.md#named-local-sockets). In this example the shell starts both programs together. The file descriptor travels over the socket. Only the receiver prints the file.

```sh
fdcat --send @demo /etc/motd | fdcat -v --listen @demo
fdcat --send /tmp/handoff /bin/fdcat | fdcat --listen /tmp/handoff > /tmp/copy
cmp /bin/fdcat /tmp/copy
netstat -x
musl-test --unix
dynamic-test --unix-dgram
dynamic-test --unix-life
```

`@demo` is an abstract name. A path under `/tmp` creates a socket directory entry, shown as `s` by `ls`. The receiver waits up to three seconds for one connection. On normal exit or timeout it removes the path only if the entry still belongs to that socket. `netstat -x` lists local endpoints, pending connections, queued data and file counts. An empty listing after the commands confirms both sides closed.

The [local socket SDK](user/lib/local.zig) supports stream, datagram and sequenced-packet pairs and named endpoints. Each direction queues up to eight 4096-byte segments. See the [control message rules](docs/userspace-and-syscalls.md#local-socket-pairs) for descriptor ownership, credentials and truncation.

## Entropy

The default QEMU launch supplies a VirtIO entropy device. Run these commands in the guest to check startup data across fork and exec, then print a separate 16-byte sample.

```sh
musl-test --entropy
busybox head -c 16 /dev/urandom | busybox od -An -tx1
```

Use `zig build test-qemu -Dvirtio-rng=false` to check boot without the device. In that configuration the kernel omits `AT_RANDOM` and both random device files. See [entropy and startup data](docs/userspace-and-syscalls.md#entropy-and-startup-data) for the supported flags and failure cases.

## Interrupts

Cater defaults to the PLIC. On [QEMU virt](https://www.qemu.org/docs/master/system/riscv/virt.html) with AIA support, try direct APLIC delivery or route wired interrupts through per-hart IMSIC files. The host options select hardware. The same kernel discovers the controller and its supervisor contexts from the device tree.

```sh
zig build run -Dirq=aplic
zig build run -Dirq=imsic -Dimsic-guests=3 -Dvirtio-pci=true
```

Inside Cater, compare the NIC's claim count before and after a gateway ping. IRQ 10 is the serial port on QEMU.

```sh
irqstat
ping
irqstat -i 10 -d 250ms -n 4
cat /proc/interrupts
```

[`irqstat`](user/apps/irqstat.zig) shows each source once with the destination CPU, hardware hart, controller context and attached devices. `-i` selects a decimal source. `-d` alone takes two samples. `-n` includes the first sample, whose delta is zero. A shared line can wake multiple devices. The `EXT` row counts external trap entries, each of which may drain several sources. See [interrupt routing](docs/vfs-and-drivers.md#interrupt-routing) for details.

### PCI interrupt modes

When `-Dirq=imsic` and `-Dvirtio-pci=true` are selected together, the Ethernet receive queue and the entropy queue can each send an MSI-X message directly to the destination hart. Use `lspci -v` to see the active IRQ, queue, vector, table size and disabled INTx pin. A device that uses INTx reports the reason for fallback. `irqstat` distinguishes `MSI-X` from `wired`. The writable disk and network transmit queue use polling.

```sh
zig build test-msix
zig build test-pci -Dirq=imsic -Dimsic-guests=3
zig build test-links -Dirq=imsic -Dvirtio-pci=true -Dmsix=false
```

`test-msix` selects its own [mixed configuration](docs/vfs-and-drivers.md#pci-message-interrupts). Two NICs share a pin, one exposes a single MSI-X vector and one offers several. All four must receive gateway replies and increase their claim counts. For other tests and interactive boots, `-Dmsix=false` removes the capability on PCI network and entropy devices.

## PCIe devices

By default, the disks, network adapter and entropy source use VirtIO-MMIO. To attach them as modern PCI devices, run the following command on the host.

```sh
zig build run -Dvirtio-pci=true
```

Run `lspci` in the guest to list the host bridge, display controller, two VirtIO disks, network adapter and entropy source. `netinfo` and `ping` work in either mode. Both modes reuse the same `cater-data.img`. Shut down with `poweroff` before switching modes.

Use `lspci -v` to see the size and width of each memory BAR, the bridge windows and which assignments Cater made at boot. A bridge line such as `Buses 01-03 kernel` means Cater assigned that downstream range. A `firmware` label marks an existing assignment. Select one function with the bus, slot and function shown by `lspci`, for example `lspci -s 00:00.0 -v`. A BAR marked `unassigned` prevents the endpoint from binding to a driver.

`zig build test-pci` clears the VirtIO memory assignments in a test kernel and checks that Cater can restore access to the disks, NIC and optional entropy source. The second boot places the NIC behind three PCIe bridges. The test clears their bus numbers and both forwarding windows on each bridge, retaining a fourth root port's firmware range. Use `-Dvirtio-rng=false` to run without the entropy source.

`zig build test-qemu -Dvirtio-pci=true` tests direct and bridged Ethernet on a temporary disk. To select a specific QEMU binary, add `-Dqemu=<path>` to the run or test command. See the [PCIe driver notes](docs/vfs-and-drivers.md#7-pcie-and-virtio-pci) for supported hardware.

## Networking

After `zig build run`, try these commands in the guest shell.

```sh
netinfo
netstat
ping
ping 10.0.2.2
nslookup example.com
ping example.com
```

`netinfo` shows local packet counts, the DHCP lease, address, gateway, DNS server and frame counters. The default setup typically assigns `10.0.2.15/24`. With no argument, `ping` probes the virtual gateway. Hostnames default to an A lookup. Use [`-6`](#ipv6-streams-and-dns) to request AAAA. External lookups and ICMP replies depend on the host network.

`httpget` uses a [blocking stream socket](docs/userspace-and-syscalls.md#ipv4-stream-sockets) to send a plain HTTP/1.0 request and prints the status line, headers and body. It accepts hostnames, IPv4 addresses and bracketed IPv6 addresses. Each family has 16 TCP slots shared between inbound and outbound connections. [`netstat`](docs/userspace-and-syscalls.md#network-diagnostics) lists listeners, TCP connections, queue sizes and bound UDP ports. To try it locally, run `python -m http.server 8080 --bind 127.0.0.1 --directory docs` from the repository root in a second host terminal. In the guest, fetch the roadmap through QEMU's default gateway.

```sh
httpget http://10.0.2.2:8080/roadmap.md > /data/roadmap.txt
cat /data/roadmap.txt
```

The [network tests](docs/vfs-and-drivers.md#network-tests) use two DHCP subnets and local UDP and TCP servers on host loopback port 53535. A second UDP server uses port 53536. QEMU forwards host loopback TCP port 53536 to guest port 2222 and UDP port 53537 to guest port 2223. Run QEMU tests sequentially on the same host. They need no public DNS access.

### Multiple network interfaces

Start `zig build run -Dnet-links=2` for two separate [QEMU networks](docs/vfs-and-drivers.md#multiple-ethernet-links). Use `-Dvirtio-pci=true` for PCI. The normal boot uses one Ethernet device. Up to four can be attached. Loopback remains available with `-Dvirtio-net=false`.

| Name | Index | Guest IPv4 address | Gateway | IPv6 prefix |
| --- | --- | --- | --- | --- |
| `eth0` | 1 | `10.0.2.15/24` | `10.0.2.2` | `fec0::/64` |
| `lo` | 2 | `127.0.0.1/8` | Local | `::1/128` |
| `eth1` | 3 | `10.42.1.42/16` | `10.42.0.2` | `fec1::/64` |
| `eth2` | 4 | `10.43.1.43/16` | `10.43.0.2` | `fec2::/64` |
| `eth3` | 5 | `10.44.1.44/16` | `10.44.0.2` | `fec3::/64` |

In the guest, wait for DHCP and for the IPv6 address to become `preferred`.

```sh
netinfo -a
netinfo -6 -i eth1
ping -I eth1
ping -6 fe80::2%eth1
busybox ifconfig -a
busybox route -n
busybox route -A inet6 -n
busybox arp -an
cat /proc/net/dev
```

`ping`, `nslookup`, `httpget`, `tcp`, `udp`, `echod`, `udpechod` and `muxd` accept `-I NAME` before their other arguments. Use `-I lo` to restrict a service to loopback. A scoped IPv6 address and an explicit interface must agree. Without a selection, the kernel prefers a matching local address, then the longest matching prefix and finally a gateway. See [socket binding and diagnostics](docs/userspace-and-syscalls.md#network-interfaces).

Run `zig build test-links` and `zig build test-links -Dvirtio-pci=true` separately on the host. Each starts with a loopback-only boot, then tests two Ethernet links with a temporary disk and host loopback port 53535 for TCP and UDP. The PCI test places the second adapter behind a bridge on the same interrupt as the first.

### Route queries

Use `netinfo -r` to list IPv4 routes, `-6` for IPv6 or `-a` for both. Add a numeric destination to see which route the kernel would use. This lookup sends no packet. These examples use the [two-interface setup](#multiple-network-interfaces).

```sh
netinfo -r -a
netinfo -r -6 -i eth1
netinfo -r 10.42.0.2
netinfo -r -i eth1 192.0.2.1
netinfo -r fe80::2%eth1
busybox ip link show dev eth1
busybox ip addr show dev eth1
busybox ip route show dev eth1
busybox ip -6 route get fec1::2
busybox ip neigh show dev eth1
```

For example, `netinfo -r -i eth1 192.0.2.1` prints `192.0.2.1 via 10.42.0.2 dev eth1 src 10.42.1.42 metric 1`. The gateway appears only for a routed destination. A scoped IPv6 destination can name the interface after `%`. Both BusyBox builds use the same [read-only Linux routing sockets](docs/userspace-and-syscalls.md#linux-route-netlink) as the [Cater SDK](user/lib/routes.zig). With no Ethernet, `netinfo -r -a` still lists the local routes.

### IPv4 loopback

Cater can communicate with itself before DHCP completes. For a session without a NIC, start `zig build run -Dvirtio-net=false`. The following commands run entirely inside the guest. Run each server in the background before its client.

```sh
ping localhost
udpechod 2468 1 &
udp --info 127.1.2.3 2468 hello
echod 2469 4 &
tcp --bench localhost 2469 65539 4
netinfo
```

The [loopback route](docs/vfs-and-drivers.md#ipv4-loopback) covers `127.0.0.1` through `127.255.255.254` and each assigned DHCP address. Packet information identifies `lo` as interface 2 for `127/8`. A packet to an assigned Ethernet address retains its owning index for replies. Each local TCP connection uses two of the 16 stream slots. A wildcard listener also accepts external traffic when Ethernet is present. Bind a specific loopback address in a [socket application](docs/userspace-and-syscalls.md#local-ipv4-addresses) to limit it to this guest.

### Broadcast and multicast

Try a multicast message on the loopback interface. These commands work with `zig build run -Dvirtio-net=false` too.

```sh
udp --listen --info --interface lo 239.1.2.3 43123 1 30000 &
netstat -g
udp --send --interface lo --ttl 7 239.1.2.3 43123 hello
wait
```

Wait for `239.1.2.3 on lo` in `netstat -g` before sending. The listener prints `ifindex=2 ttl=7` and the bytes `hello`. It stops after one packet or a 30-second timeout. The last two listener arguments are the packet count and the timeout in milliseconds per packet. The defaults are one packet and 2000 ms.

Select `eth0` or a local IPv4 address to change the multicast interface. A multicast TTL of zero keeps the packet local. `--no-loop` disables local delivery of outgoing multicast. To receive broadcasts, listen on `0.0.0.0`. Sending to `255.255.255.255` or the current subnet broadcast requires `udp --send --broadcast` and a DHCP lease. Each socket can join eight groups and queue four datagrams. See the [socket options](docs/userspace-and-syscalls.md#broadcast-and-multicast) and [packet delivery rules](docs/vfs-and-drivers.md#ipv4-group-delivery).

Run `zig build test-groups` on the host to check Ethernet delivery. This boots a temporary guest, assigns `192.0.2.42/24` and exchanges broadcasts, multicast packets and IGMP queries with an [isolated peer](tools/group_link.zig). The test sends no traffic to the physical LAN.

### IPv6 addresses and datagrams

`netinfo -6` shows address state, the advertised route, DNS server if present, MTU, neighbor cache and traffic counters. `lo` has `::1` even without a NIC. With Ethernet, wait for `preferred` before using the link-local or advertised address. `ping -6` with no target probes the router.

```sh
netinfo -6
ping -6 ::1
ping -6
udp -6 --listen --info ff02::ca7e%lo 43126 1 10000 &
netstat -6
udp -6 --send --interface lo --ttl 7 --tos 9 ff02::ca7e 43126 hello
wait
```

The receiver prints the destination, interface, hop limit, traffic class, arrival time and `hello`. Use `%eth0` or `%1` for the first Ethernet zone and `%lo` or `%2` for local traffic. With `zig build run -Dvirtio-net=false`, omit the router probe. Both `musl-test --ipv6-race` and `dynamic-test --ipv6-multicast` work offline.

Run `zig build test-ipv6` on the host to verify [discovery and routing](docs/vfs-and-drivers.md#ipv6-discovery-and-routing) on a private Ethernet link. Pass `-Dvirtio-pci=true` to test PCI. [IPv6 sockets](docs/userspace-and-syscalls.md#ipv6-datagram-sockets) have a separate port table. A datagram fits in one frame, up to 1452 payload bytes at MTU 1500.

### IPv6 streams and DNS

Use `-6` with `nslookup`, `ping`, `udp`, `tcp` and `httpget` to request [AAAA records](https://www.rfc-editor.org/rfc/rfc3596.html). `localhost` resolves to `::1` without a network device. Try a benchmark and a datagram exchange in the Cater shell. Wait for each server to print its listening address before sending.

```text
nslookup -6 localhost
echod -6 43127 3 &
netstat -6t
tcp -6 --bench localhost 43127 20577 3
wait
udpechod -6 43127 1 &
udp -6 --info ::1 43127 echo
wait
netstat -6t
```

The benchmark verifies 61,731 bytes. Each local stream uses two slots. `echod -6 --fork` runs a process per client. `muxd -6` serves TCP and UDP. To serve IPv4 and IPv6 together, use `muxd --dual` with a separate [listener](docs/userspace-and-syscalls.md#ipv6-stream-sockets) for each family. Press `q` to drain active clients.

`nslookup [-6] name [server [port]]` accepts a numeric server in either family. With no explicit server, AAAA lookups prefer the router's advertised resolver and A lookups prefer DHCP. The other source is used when the preferred configuration is unavailable. A matching truncated response triggers a TCP retry to the same server and port.

Use `httpget -6 http://example.com/` for a name or `httpget http://[2001:db8::7]:8080/docs` for the [literal address syntax](https://www.rfc-editor.org/rfc/rfc3986.html#section-3.2.2). Replace the documentation address with a reachable server. The private `zig build test-ipv6` link supplies both DNS and HTTP without Internet access. It also tests inbound streams, bad checksums, retransmission and half-close.

### TCP transfers

Run `zig build tcp-echo` in a host terminal to start a concurrent echo server on `127.0.0.1:53538`. Boot Cater with `zig build run` in another terminal. In the guest, use [`tcp`](user/apps/tcp.zig) to send a pipe or file, then measure four simultaneous streams.

```sh
echo Cater | tcp 10.0.2.2 53538 -
tcp 10.0.2.2 53538 /etc/motd > /data/motd.txt
cat /data/motd.txt
tcp --bench 10.0.2.2 53538 262147 4
```

The first two transfers should print `Cater` and save the welcome message. With no input argument, `tcp <host> <port>` half-closes immediately and writes the response to stdout. Use `-` for standard input. After ten seconds without a ready descriptor the command reports a timeout.

`--bench` takes bytes per stream and an optional stream count from 1 to 16. It checks the echoed bytes on each connection and reports aggregate KiB/s in each direction, peak unacknowledged bytes on one connection and total retransmissions. Timing starts after all connections open and ends at the last EOF. [`netstat -t`](docs/userspace-and-syscalls.md#network-diagnostics) shows live TCP windows, reordering, RTT and loss counters. Stop the host server with Ctrl+C.

### TCP echo server

Start QEMU with `zig build run -Decho-port=53536` to forward `127.0.0.1:53536` on the host to guest TCP port 2222. Interactive runs disable forwarding by default.

Run `echod 2222 1` in the guest. Once it reports that it is listening, run this in a second host terminal.

```sh
python -c "import socket; s = socket.create_connection(('127.0.0.1', 53536)); s.sendall(b'Cater'); s.shutdown(socket.SHUT_WR); print(s.makefile('rb').read()); s.close()"
```

The client prints `b'Cater'` and the guest returns to the shell. [`echod`](docs/vfs-and-drivers.md#tcp-servers) defaults to port 2222. Omit the connection count to keep serving in the foreground. A single process uses [nonblocking sockets and `epoll`](docs/userspace-and-syscalls.md#event-descriptors) to handle up to eight clients, each with a 30-second idle timeout. Run `echod --fork 2222 1` to try the same exchange with a child process.

### UDP client and server

Start QEMU with `zig build run -Dudp-port=53537`. Run `udpechod 2223 1` in Cater. Once it is listening, send a packet from another host terminal.

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.sendto(b'Cater', ('127.0.0.1', 53537)); print(s.recv(1472)); s.close()"
```

The host prints `b'Cater'`. The server returns to the shell after one packet. Omit the count to keep listening. The forwarding rule binds only to host loopback and can be combined with `-Decho-port`.

To try the [UDP client](docs/userspace-and-syscalls.md#ipv4-datagram-sockets), start this one-shot responder on the host.

```sh
python -c "import socket; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind(('127.0.0.1', 53536)); data, peer = s.recvfrom(1472); s.sendto(data, peer); s.close()"
```

Run `udp 10.0.2.2 53536 Cater 2000` in the guest. The client accepts an IP address or hostname, a port, a message and an optional receive timeout in milliseconds. It writes the reply bytes directly to stdout. Both tools preserve datagrams up to 1472 bytes on IPv4 and 1452 bytes on IPv6 at MTU 1500. `netstat` shows each connected UDP peer and its drop count.

To inspect [packet metadata](docs/userspace-and-syscalls.md#udp-control-messages), restart the host responder and run the following in Cater.

```sh
udp --info --ttl 48 --tos 16 10.0.2.2 53536 Cater > /tmp/reply
cat /tmp/reply
```

The command sets TTL and type of service on the outgoing packet. It prints the reply's local address, port, interface index, TTL, type of service, Unix arrival time and queue overflows to stderr. The file contains only the reply. Omit either send option to keep the socket default.

### Mixed TCP and UDP server

Start QEMU with both loopback forwards enabled.

```sh
zig build run -Decho-port=53536 -Dudp-port=53537
```

Run `muxd` in Cater. Try the [TCP](#tcp-echo-server) and [UDP](#udp-client-and-server) clients above against the same guest. The service listens on TCP 2222 and UDP 2223 and accepts up to eight streams. Each stream keeps its own pending output so a slow reader leaves the other clients free to make progress.

Press `q` in Cater or close the service's input pipe to stop accepting clients. Active streams can finish and close, with a 30-second idle limit. On exit, `muxd` reports connections, datagrams and [wait counters](docs/userspace-and-syscalls.md#descriptor-flags-and-readiness). Use `muxd tcp-port udp-port` to select other guest ports. The built-in QEMU forwards always target 2222 and 2223.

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

[`tee`](user/apps/tee.zig) copies its input to standard output and up to 32 files. Use `-a` to append, `-i` to ignore SIGINT and `--` before a path starting with a dash. If one file fails, the other outputs continue. A private intermediate pipe keeps competing readers from changing the bytes sent to the file. The tool checks for the same input file before truncating a destination. [`cat`](user/apps/cat.zig) accepts `-` for standard input and uses `splice` on supported pipe paths. [`cp`](user/apps/cp.zig) uses `copy_file_range` and retains the buffered path for generated files.

The shell groups up to eight stages in one job and applies output redirection to the last command. Use `pfiles -v` to see queued bytes and capacity on either end of a pipe. The [transfer calls](docs/userspace-and-syscalls.md#file-and-pipe-transfers) move up to 4096 bytes per call. They use kernel buffers and allow short results.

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

The writer holds an exclusive lock. The reader prints `ready` after the writer releases it. [`lslocks`](user/apps/lslocks.zig) pairs `WAIT` rows with the first conflicting `HELD` row by ID. Use `-p pid` or `-i inode` to filter and `-n` to omit the header. Open file description (OFD) ranges show PID `-1`. The [snapshot](docs/vfs-and-drivers.md#advisory-locks) is local to this boot.

[`flock`](user/apps/flock.zig) waits by default. Use `-n` for an immediate attempt or `-w 250ms` for a deadline. `-E 75` sets the conflict exit code. `-F` replaces the launcher with the command. With `-o` only the waiting parent retains the lock across exec. A lone descriptor number operates on an inherited file, so `flock -u 3` releases its whole-file lock.

```sh
flock -w 250ms -E 75 /tmp/holder -c 'echo saved >> /tmp/log'
flock --start 16 --length 8 /tmp/index lslocks
musl-test --locks-wait
dynamic-test --locks-race
```

`--fcntl`, `--start` or `--length` selects an OFD byte range. Length zero includes future growth. [Process and OFD ranges](docs/userspace-and-syscalls.md#advisory-locks) can block each other. Whole-file `flock` uses an independent set of locks. All three are advisory. A program can still read and write without requesting a lock.

## System logs

Inspect boot diagnostics, write an application record and follow new warnings for up to ten idle seconds.

```sh
dmesg -k --count 10
logger -k -p local0.warn -t worker queue full
dmesg -u -f local0 -l warn+
dmesg -W -l warn+ --timeout 10s
```

[`dmesg`](user/apps/dmesg.zig) normally starts at the last clear mark. `--all` starts at the oldest retained entry. `-w` follows after replay and `-W` starts at the end. `-t` omits timestamps, `-r` prints numeric priorities and `--stats` reports the byte capacity and unread classic stream size. `-C` and `-c` advance the clear mark, with `-c` also printing the classic snapshot. `-D`, `-E` and `-n 1` through `-n 8` control kernel console output. User messages stay off the console.

Start the foreground [receiver](user/apps/syslogd.zig) as a shell job. Wait for `listening /dev/log` before sending. It releases the socket after two datagrams. `--timeout` returns 124 on idle expiry.

```sh
syslogd -v -O /data/messages -s 64 -b 2 --count 2 --timeout 30s &
logger -p daemon.notice -t backup starting
busybox logger -t backup finished
wait
tail -n 2 /data/messages
```

The default file is `/tmp/messages`. `-s` sets the rotation size in KiB. `-b 2` keeps `.0` and `.1`, newest first. `-b 0` truncates in place and `-s 0` disables rotation. A single large message stays intact in an empty file. `SIGHUP` reopens the file after an external rename. `SIGINT` and `SIGTERM` stop the service. `-O -` selects stdout and `-K` forwards to `/dev/kmsg`. `-l warn` accepts warnings and more urgent records. Every output line identifies the sender using kernel-provided credentials.

[`logger`](user/apps/logger.zig) reads stdin by line if given no text. Its 960-byte limit includes the priority prefix and tag. `-s` also prints to stderr. Use `-u path` on both tools to select another local socket in RAM. The pinned BusyBox receiver needs `busybox syslogd -n -L -O /tmp/busy.log` for local delivery. It can leave `/dev/log` behind. Check `netstat -x` and remove a stale name with `busybox rm /dev/log` only after its owner has stopped.

The [log interfaces](docs/userspace-and-syscalls.md#system-logs) retain 256 records. Slow readers get a loss indication. Only files on the data disk survive reboot.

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

[`inotify`](user/apps/inotify.zig) prints the watch number, event names, cookie and path. It escapes nonprinting bytes and backslashes. Repeat `-e` to combine filters. `-x` excludes later activity on unlinked children. The idle timeout returns 124. Queue overflow exits with status 1 because a fresh scan is required. Use `pfiles -v PID` to inspect queued bytes and watch counts. BusyBox supports `busybox inotifyd - /tmp/changes:ndx`.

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

[`tail`](user/apps/tail.zig) prints the last ten lines by default. Counts beginning with `+` start at a one-based line or byte. Use `-q` or `-v` to suppress or force headers on multiple inputs. For a single regular file, `-f` follows the original open description through a rename. `-F` follows the name and retries missing files. It reads a replacement from the beginning. After detecting a smaller file it resumes at zero. A truncate followed by a fast rewrite past the old offset can escape size checks.

[File watches](docs/userspace-and-syscalls.md#file-notifications) cover direct children and individual inodes on RAM, FAT32 and the boot archive. Try `musl-test --notify-moves` and `dynamic-test --notify-race`. The queues live for one boot.

## Saving files

On the first `zig build run`, the launcher creates `cater-data.img` in the project root. Try these commands in the shell.

```sh
mkdir "/data/Project Notes"
cd "/data/Project Notes"
mkdir archive
echo hello > "archive/My report.txt"
echo Cater >> "archive/My report.txt"
poweroff
```

Run `zig build run` again. The first three commands below list the saved file and print both lines. The remaining commands remove the example file and its empty directories.

```sh
cd "/data/Project Notes"
ls archive
cat "archive/My report.txt"
rm "archive/My report.txt"
rmdir archive
cd /data
rmdir "Project Notes"
```

Use single or double quotes around paths containing spaces. Each file or directory name can contain up to 128 UTF-8 bytes. ASCII letters match regardless of case. Directories grow as entries are added.

M13 data images work without reformatting. Back up `cater-data.img` with QEMU shut down before using new features. M13 kernels cannot mount images containing subdirectories or long names. Automated tests use a temporary disk and keep the boot image read-only.

### Checking a data disk

Shut down the guest and stop other writers first. Run on the host from the project root. The default input is `cater-data.img`. The checker accepts unpartitioned Cater data disks. The GPT/UEFI boot image has a different layout.

```sh
zig build fatcheck
zig build fatcheck -- --json cater-data.img
```

`zig build` also installs `zig-out/bin/fatcheck` (`fatcheck.exe` on Windows). Run the executable directly to preserve its exit code in scripts. The Zig build runner treats any nonzero exit as a failed step.

| Exit | Result | Next action |
| --- | --- | --- |
| 0 | `clean` | The supported metadata checks passed. |
| 1 | `rollback` or `replay` | Save a backup. Let a journal-aware Cater kernel mount a copy, shut down and check that copy again. |
| 2 | `corrupt` | Preserve the original. Inspect the reported sector, directory slot or cluster on a copy. |
| 3 | Usage or host error | Check the path, file size, permissions and whether a writer is active. |

The [offline checker](docs/vfs-and-drivers.md#offline-integrity-checks) never repairs the image. It checks the file's SHA-256 before and after inspection. This confirms that the two reads agree. It cannot tell whether arbitrary file contents match their intended values.

### Moving and editing files

In Cater, create a file on the data disk, move it to a new name and overwrite the first five bytes.

```sh
cd /data
echo hello > draft.txt
mv -n draft.txt "Final note.txt"
mmap "Final note.txt" 0 Cater
sync "Final note.txt"
mmap "Final note.txt"
```

The final command prints `Cater`. After `poweroff` and another `zig build run`, try `cat "/data/Final note.txt"`. Use a fresh name for another run. `mv -n` refuses an existing destination. Plain `mv` can replace a closed file. Both paths must belong to the same writable mount, either `/data` or `/tmp`. Moving an ancestor updates the shell prompt and `pwd`. Give the exact destination path, including the filename.

`mmap file` prints a snapshot. `mmap file byte-offset text` writes within the existing size and waits for `msync`. Offsets count bytes from zero. `sync path` flushes that file or directory. The [recovery log](docs/vfs-and-drivers.md#write-ordering-and-failures) protects individual metadata operations and writes of up to 4096 bytes per transaction. A larger update can leave a completed prefix. Use a temporary file, sync it and rename it to publish a complete replacement.

### File timestamps

```sh
touch -d 2000-02-29T00:00:01.123456789Z /tmp/example
stat /tmp/example
cp -p /tmp/example /data/example
stat -c '%n %X %Y %W' /tmp/example /data/example
date -r /data/example -I
ls -l /data
```

[`touch`](user/apps/touch.zig) sets the access and modification times. Use `-a` or `-m` to change only one field, `-r FILE` to copy a reference pair and `-c` to skip missing targets. [`stat`](user/apps/stat.zig) shows UTC times. `%X`, `%Y`, `%Z` and `%W` print Unix seconds for access, modification, metadata change and birth. A missing birth time appears as `-` or zero seconds. `stat -L` follows the final link. `ls -lu` and `ls -lc` select access and change times. `date -r FILE` formats the last modification.

`/tmp` keeps nanosecond fields. [FAT32](docs/vfs-and-drivers.md#file-times) stores access dates, two-second modification times and hundredths for creation, all in UTC. The example's modification time becomes `00:00:00` on `/data`. Change time is separate while mounted and uses the last modification time on remount.

### Resizing and probing files

Use a fresh path on the data disk. This example creates a 12345-byte file, edits its third page and checks what happens after shrinking and growing it again.

```sh
cd /data
truncate -s 12345 "test file"
mmap --probe "test file" 9000
mmap "test file" 9000 Cater
mmap --probe "test file" 9000
truncate -s 8999 "test file"
truncate -s 12345 "test file"
mmap --probe "test file" 9000
rm "test file"
```

The three probes show `0x00`, `0x43` (the letter `C`) and `0x00`. Each probe opens a fresh shared view. `pages=4 resident=0->1` means the view spans four pages and touching one byte installed one translation. The count applies to the process's view. Other processes can share the underlying data.

`truncate -s bytes file` creates a missing file or sets its exact length on `/data` or `/tmp`. It discards bytes above a smaller length. Growth exposes zeros. [Shared mappings](docs/userspace-and-syscalls.md#changing-the-file-size) and `mmap --probe` require `/data`. Touching a page entirely beyond EOF terminates the accessing process with `SIGBUS`.

### Copying and comparing trees

Run this in the guest with a fresh destination. The last command prints `/data/backup/sub/note.txt`. The backup survives a reboot.

```sh
mkdir /tmp/notes
mkdir /tmp/notes/sub
echo hello > /tmp/notes/sub/note.txt
cp -r /tmp/notes /data/backup
cmp /tmp/notes/sub/note.txt /data/backup/sub/note.txt
find /data/backup -name note.txt
```

- `cp [-rnp] source destination` copies binary files between mounts. Use `-r` for a directory and `-n` to reject an existing file. `-p` or `--preserve=timestamps` preserves access and modification times for files and directories within the target filesystem's precision. An existing destination directory receives the source basename. Copying a tree into itself fails.
- `cmp first second` is silent on equality. It reports the first differing byte starting at 1 or the shorter file's length. Exit codes are 0 for equality, 1 for a difference and 2 for an error.
- `find [path] [-name basename]` defaults to `.` and uses an exact, case-sensitive name. The [walker](user/lib/directory.zig) handles up to 24 directory levels including the starting directory, subject to available descriptors.

`cp` writes each regular file to a temporary name in the destination directory, synchronizes it, closes it and renames it into place. A failed copy can leave earlier files and directories in the tree. An interrupted process or power loss can also leave a temporary file. The tool copies contents and directory structure only.

## Documentation

- [AGENTS.md](AGENTS.md) — Contributor & AI agent engineering handbook
- [docs/architecture.md](docs/architecture.md) — Layered kernel architecture
- [docs/boot-and-hal.md](docs/boot-and-hal.md) — Limine handoff, `BootInfo` contract & multi-arch porting guide
- [docs/memory-management.md](docs/memory-management.md) — HHDM, Buddy PMM, Slab heap & VMAR/VMO design
- [docs/concurrency-and-smp.md](docs/concurrency-and-smp.md) — Per-CPU state, 7-rank lock hierarchy & SMP scheduler
- [docs/object-and-ipc.md](docs/object-and-ipc.md) — Reference-counted objects, capability handles & Channel IPC
- [docs/userspace-and-syscalls.md](docs/userspace-and-syscalls.md) — U-mode isolation, CoW/`SUM=0` `usercopy`, ELF64 loader & dual syscall tables
- [docs/vfs-and-drivers.md](docs/vfs-and-drivers.md) — VFS (`FileObject`, `tarfs`/`ramfs`/`devfs`/`fatfs`/`pipe`), initrd and interrupt delivery
- [docs/coding-style-and-git.md](docs/coding-style-and-git.md) — Zig style conventions, comments & Git branching workflow

## License

Licensed under the [MIT License](LICENSE).
