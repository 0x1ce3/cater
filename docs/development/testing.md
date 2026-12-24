# Build and test commands

Pass `-j1` to each build and test on memory-constrained hosts. Select the same `-Darch` for host tests, images and each device fixture. Keep QEMU tests sequential because they share firmware state and loopback ports. See the [coverage map](coverage.md) for expected results.

The default image boots `/bin/init`. Use `zig build run -Dprobes=true`
for the shell examples below that invoke `utest`, `musl-test`,
`dynamic-test` or `glibc-test`. Device fixtures select that payload
automatically. `test-services` always boots the ordinary system archive
twice and checks the release, runtimes and absence of test files. `test-qemu`, `test-pci` and `-Dktest=true` also enable
kernel suites and require a successful handoff to `/bin/utest`.
Selecting `-Duser-symbols=utest` implies the verification payload.

| Command | Purpose |
| :--- | :--- |
| `zig build` | Compile the host `fatcheck` and `extcheck` tools, `cater.elf`, 61 U-mode programs (57 Cater apps, getconf and three BusyBox builds), musl and GNU interpreters and four runtime libraries, `initrd.tar`, and GPT+FAT32 UEFI disk image (`zig-out/img/cater-<arch>.img`). |
| `zig build -Duser-symbols=timeout` | Retain debug information for a named Cater user program in the boot archive. |
| `zig build fmt` | Format all Zig files in place (`build.zig`, `build/`, `abi/`, `kernel/`, `tools/`, `userspace/`). |
| `zig build fmt-check` | Verify zero formatting diffs (CI & pre-commit gate). |
| `zig build test` | Run six host unit-test roots for ABI, kernel, commands, SDK, tools and disks, plus the uncached dependency graph check. Exercise the offline FAT checker on a malformed volume. See [host coverage](coverage.md). |
| `zig build fatcheck -- --json .cater/disks/fat32.img` | Inspect an offline data disk without writing it. Stop QEMU first. Use [the installed executable](../guides/storage.md#checking-a-data-disk) for exact exit codes. |
| `zig build initrd -Darch=aarch64 -j1` | Install the standalone guest archive for the selected target. |
| `zig build opensbi -Doptimize=ReleaseSmall -Dext4=false -j1` | Build the direct RISC-V kernel with an embedded native archive. Follow the [board guide](../../boards/README.md) to package it. |
| `zig build console -j1 -- PORT` | Open the [serial console](../../boards/README.md#serial-console) on Windows or Linux. Use `console-bin` to install the executable separately. |
| `zig build test-qemu -Darch=aarch64 -j1` | Use the same suites, order and recovery checks with GICv3, PL011 and the Arm timer. Repeat with `-Doptimize=safe` and with `-Dvirtio-pci=true`. |
| `zig build test-msix -Darch=aarch64 -j1` | Check two devices sharing one SPI and two independently delivered LPIs. Also run `test-pci`, `test-groups`, `test-ipv6` and `test-links` for this target. Repeat `test-links` over PCI with MSI-X enabled and disabled. |
| `zig build test-qemu -Darch=x86_64 -j1` | Check four Q35 CPUs, ACPI, CMOS, the APIC timer, serial I/O and PCI devices. Repeat with `-Doptimize=safe` and with `-Dmsix=false`. |
| `zig build test-msix -Darch=x86_64 -j1` | Check shared IRQ 21 and separate APIC messages. Run `test-pci`, `test-groups`, `test-ipv6` and `test-links` on the same guest. Repeat `test-links` with `-Dmsix=false`. Q35 always uses PCI. |
| `zig build test-qemu -j1` | Boot four CPUs twice on a temporary disk. Check eight kernel suites and 279 guest suites on each boot, ordered serial reports, offline disk recovery and a clean shutdown. The watchdog allows 240 seconds per boot. See the [coverage map](coverage.md). |
| `zig build test-links` and `zig build test-links -Dvirtio-pci=true` | Check [route queries](../guides/networking.md#route-queries) without Ethernet and on [two independent networks](../guides/networking.md#multiple-network-interfaces) under both musl runtimes. Verify DHCP, SLAAC, scope and source selection, overlapping ports, multicast isolation, packet information, concurrent traffic, BusyBox reports and shared PCI interrupts. |
| `zig build run -Dprobes=true -Dnet-links=4` with `netinfo -a`, `netinfo -r -a`, `ping -I eth3`, `busybox ip addr`, `dynamic-test --links-records` and `musl-test --netlink-routes` | Check all four [Ethernet links](../subsystems/networking.md#multiple-ethernet-links), routing tables and retained counters. |
| `zig build test-ipv6` and `zig build test-ipv6 -Dvirtio-pci=true` | Verify [IPv6 addressing and datagrams](../guides/networking.md#ipv6-addresses-and-datagrams) using an independent Ethernet peer. Check DAD, SLAAC, router and neighbor discovery, MTU, UDP checksums, direct and routed traffic, cold sends, failed resolution, ICMPv6 echo, MLDv1, incoming and outgoing streams, MSS, retransmission, DNS over both transports and HTTP with both forms of the Host field. Run both musl clients and check `netstat -6t`. |
| `zig build test-groups` and `zig build test-groups -Dvirtio-pci=true` | Check [broadcast and multicast](../guides/networking.md#broadcast-and-multicast) with both musl clients and a private Ethernet peer. Verify DHCP, TTLs, checksums, IGMP queries, reports and leaves, local copies and `netstat -g`. |
| `zig build run -Dprobes=true -Dvirtio-net=false` with `ping localhost`, `netinfo`, `musl-test --loopback-pressure` and `dynamic-test --loopback-race` | Inspect [IPv4 loopback](../guides/networking.md#ipv4-loopback) and test connections and backpressure without Ethernet. |
| `zig build test-qemu -Dclock=firmware` and `zig build test-qemu -Dclock=uptime` | Check [clock fallback](../guides/monitoring.md#wall-clock), absent RTC nodes and absolute deadlines on both boots. |
| `zig build run -Dprobes=true` with `touch -d 2000-02-29 /tmp/demo`, `cp -p /tmp/demo /data/demo`, `stat /data/demo`, `musl-test --file-time-race` and `dynamic-test --fat-times` | Check [file timestamps](../guides/storage.md#file-timestamps), concurrent updates and disk precision. |
| `zig build run -Dprobes=true` with `date --rtc`, `busybox hwclock -ru`, `musl-test --wall-clock` and `dynamic-test --wall-timers` | Compare UTC and elapsed clocks and verify timer delivery. |
| `zig build test-services -Dvirtio-rng=false` | Exercise both service boots without the entropy device and check that both random nodes are absent. |
| `zig build test-qemu -Dvirtio-rng=false` | Diagnostic only. Suite 40 verifies absent `AT_RANDOM` and `ENODEV`. [GNU startup](../userspace/overview.md#gnu-runtime) then fails in suite 273. Enable the default RNG for the full suite. |
| `zig build test-qemu -Dirq=aplic` and `zig build test-qemu -Dirq=imsic -Dimsic-guests=3 -Dvirtio-pci=true` | Verify [interrupt delivery](../guides/hardware.md#interrupts) with APLIC direct targets and supervisor IMSIC files. Check `irqstat -d 100ms -n 3`, `cat /proc/interrupts` and `zig build test-links -Dirq=imsic -Dvirtio-pci=true -Dmsix=false` for shared lines. |
| `zig build test-msix` and `zig build test-pci -Dirq=imsic -Dimsic-guests=3` | Check [PCI interrupt modes](../guides/hardware.md#pci-interrupt-modes) on a direct NIC, through nested bridges and across four NICs. Verify shared pins, single-vector devices, queue binding and dedicated claim counts. |
| `zig build test-pci` and `zig build test-pci -Doptimize=safe` | Verify [PCI bus and memory assignment](../subsystems/drivers.md#enumeration-and-resource-ownership) with cleared VirtIO BARs on the root bus and behind three unnumbered bridges. Check the retained sibling, route depth, forwarding windows, device access, IRQ routing, persistence and `lspci -v`. |
| `zig build test-qemu -Dvirtio-pci=true` | Use modern VirtIO-PCI disks and entropy. Test direct and bridged PCI Ethernet. Check the userspace PCI inventory. |
| `zig build run -Dprobes=true` with `taskset 2 nice -n 5 chrt -bR 0 ps -L -p 0`, `musl-test --sched-stats` and `dynamic-test --priority` | Inspect [scheduling policies and priority](../guides/processes.md#scheduling-and-priority), measure weighted shares and verify nice ceilings. |
| `zig build run -Dprobes=true` with `taskset -c 0,2 threads 8`, `ps -L -t`, `musl-test --migrate` and `dynamic-test --affinity-race` | Check [CPU affinity](../guides/processes.md#cpu-affinity), migrations and concurrent updates. |
| `zig build run -Dprobes=true` with `ps -t -m`, `prlimit --stack=131072: ps -m -p 0`, `musl-test --vm-limits` and `dynamic-test --vm-race` | Inspect [memory limits](../guides/processes.md#memory-limits) and verify concurrent mapping charges. |
| `zig build run -Dprobes=true` with `prlimit -p 1 --nofile`, `prlimit --nofile=8: prlimit --nofile` and `dynamic-test --cpu-limits` | Inspect [resource limits](../guides/processes.md#resource-limits) and check command isolation. |
| `zig build run -Dprobes=true` with `timeout --cpu 100ms busybox sleep 0.35`, `musl-test --timer-life` and `dynamic-test --cpu-sleep` | Verify [process timers](../userspace/processes.md#interval-and-posix-timers), CPU budgets and signal delivery. |
| `zig build run -Dprobes=true` with `time -v threads 8`, `ps -t`, `musl-test --cpu-clocks` and `dynamic-test --spawn` | Check [CPU and resource usage](../guides/processes.md#cpu-time-and-resource-usage) and shared-image process launch. |
| `zig build run -Dprobes=true` with `top -b1n2 -d 100ms`, `free -h`, `vmstat 200ms 4`, `musl-test --system-memory` and `dynamic-test --system-cpu` | Inspect [system monitoring](../guides/monitoring.md#system-monitoring), per-CPU usage and shared file cache counts. |
| `zig build run -Dprobes=true` with `pfiles -v 1`, `busybox ps -T -o pid,ppid,etime,comm,args`, `musl-test --proc-life` and `dynamic-test --proc-race` | Check [process inspection](../guides/monitoring.md#process-inspection), retained records and descriptor reuse. |
| `zig build run -Dprobes=true` with `script -qet /tmp/t /tmp/log -- tty -v`, `scriptreplay --check /tmp/t /tmp/log`, `musl-test --recording` and `dynamic-test --record-io` | Exercise [recording and playback](../guides/terminal.md#recording-a-terminal-session) and check terminal restoration. |
| `zig build run -Dprobes=true` with `tty -v`, `busybox script -q -c 'tty -a' /tmp/session`, `musl-test --pty-jobs` and `dynamic-test --pty-pressure` | Inspect [pseudoterminal sessions](../guides/terminal.md#pseudoterminals), foreground handoff and duplex I/O. |
| `zig build run -Dprobes=true` with `logger -k -p daemon.warn test`, `dmesg -l warn+`, `musl-test --log-overrun` and `dynamic-test --log-race` | Check [system logs](../guides/io.md#system-logs), replay, independent readers and concurrent delivery. |
| `zig build run -Dprobes=true` with `inotify -v -e create,move,delete /tmp`, `tail -F -n0 /tmp/log`, `musl-test --notify-moves` and `dynamic-test --notify-race` | Check [file watches and log following](../guides/io.md#file-notifications-and-log-following), move cookies, concurrent readers and rotation. |
| `zig build run -Dprobes=true` with `flock --start 16 --length 8 /tmp/index lslocks`, `musl-test --locks-wait` and `dynamic-test --locks-race` | Inspect [advisory locks](../guides/io.md#advisory-locks), waiters, conflict ranges and release on close. |
| `zig build run -Dprobes=true` with `echo Cater \| tee /tmp/a \| cat \| tee /tmp/b \| cat`, `cmp /tmp/a /tmp/b`, `musl-test --transfer-interrupt` and `dynamic-test --transfer-tcp` | Verify [file and pipe transfers](../guides/io.md#file-and-pipe-transfers), live pipe sizes and short stream transfers. |
| `zig build run -Dprobes=true` with `cat \| cat`, Ctrl+Z, `jobs`, `bg`, `wait`, `fg` and Ctrl+C | Exercise [terminal and shell jobs](../guides/terminal.md#terminal-and-shell-jobs). Check `busybox tty`, `busybox stty -a`, `musl-test --terminal` and `dynamic-test --terminal-jobs`. |
| `zig build run -Dprobes=true` with `ps`, `setsid -w ps -s 0`, `musl-test --groups` and `dynamic-test --waitid` | Inspect [process groups and sessions](../guides/terminal.md#process-groups-and-sessions) and verify child transitions. |
| `zig build run -Dprobes=true` with `timeout -v -k 200ms 100ms busybox sleep 5`, `musl-test --signalfd` and `dynamic-test --timeout` | Verify [timed commands](../guides/processes.md#timed-commands), signal records and forwarding. |
| `zig build run -Dprobes=true` with `events 10 5`, `musl-test --epoll` and `dynamic-test --epoll-wait` | Measure [timer deadlines and eventfd round trips](../guides/processes.md#event-descriptors) and check multiplexed waits. |
| `zig build run` with `fdcat --send @demo /etc/motd \| fdcat -v --listen @demo` and `netstat -x` | Try [local socket handoff](../guides/networking.md#local-sockets) and inspect live local endpoints. |
| `zig build run -Dprobes=true` with `threads 8`, `musl-test --threads` and `dynamic-test --futex` | Inspect [thread IDs and CPU assignment](../guides/linux.md#threads) and exercise musl synchronization. |
| `zig build run` with `mv`, `sync`, `truncate` and `mmap` in the guest | Exercise [persistent file operations](../guides/storage.md#moving-and-editing-files) on the interactive data disk. |
| `zig build tcp-echo` | Run a host echo peer on `127.0.0.1:53538` for guest `tcp` transfers and `tcp --bench`. |
| `zig build run -Decho-port=53536 -Dudp-port=53537` | Forward both loopback ports for `muxd`. Press `q` in the guest to stop accepting and drain active clients. |
| `zig build run -Decho-port=53536` | Forward host loopback port 53536 to guest TCP port 2222 for `echod`. |
| `zig build run -Dudp-port=53537` | Forward host loopback port 53537 to guest UDP port 2223 for `udpechod`. |
| `zig build test-fat12 -j1`, `test-fat16`, `test-fat32`, `test-exfat` | Run two normal boots with [FatFs](../guides/storage.md#choosing-a-fat-disk). Verify directory moves, name matching, replacement, services and interrupted writes. Use `-- --seed SOURCE --save NEW` to keep the result. Inspect with `fatcheck`, export to a new raw image and run `fsck.fat -n` or `fsck.exfat -n`. |
| `zig build test-ext2 -j1` | Boot the normal image twice on a separate [ext2 volume](../guides/storage.md#using-ext2). Verify links, permissions, directory moves, orphaned files, sparse allocation, program execution, service startup, interrupted home writes and replay. Repeat on each target. |
| `zig build test-ext3 -j1`, `zig build test-ext4 -j1` | Run the same checks with lwext4 journaled formats. Pass `-- --seed SOURCE --save NEW` to exercise an external image and verify the output with `e2fsck -fn NEW`. |
| `zig build -Dext4=false test -j1` | Run all host checks with both GPL modules excluded. Repeat `test-ext2` in this configuration and inspect [distribution contents](../../DISTRIBUTION.md). |
| `zig build test-media -j1 -Dmedia=media/test.iso` | Verify the [read-only imports](#checking-import-media) alongside writable FAT storage. Repeat with `media/test.ntfs` and each `-Darch`. |
| `zig build test-services -j1` | Boot the normal `/bin/init` image twice on a private disk. Check startup edits, readiness and session checks, dependency loss and recovery, invalid updates, restart limits and log persistence. Repeat with each `-Darch`. |
| `zig build run` | Boot PID 1 `/bin/init` and `/bin/sh` on four CPUs, with `bochs-display` Flanterm output and interrupt-driven serial I/O. The runner uses `virt,acpi=off` on RISC-V, adds `gic-version=3` on Arm and uses `q35` on x86-64. |
| `zig build prune` | After builds stop, retain at least two local copies per image, initrd, kernel, app and host tool. Include Zig's local configuration program and the cache cleaner. Reserve as many test binaries as test roots for both naming conventions. Preserve the running cleaner and compiler outputs with live manifests. Retire matching objects and debug files with each removed binary and invalidate retired archive steps. Use `zig build prune -- --dry-run` for a preview. |
| `zig build setup-hooks` | Enable the formatting and commit message hooks. The latter uses Python 3. |

## Checking import media

On Linux install genisoimage and ntfs-3g. Use a fresh directory for
[the fixture generator](../../scripts/media_fixtures.py). The images
contain a 12289-byte binary file, text and an empty file. ISO additionally
has a nested directory and a multi-block root. NTFS has a spaced name.
No loop device or mounted host partition is needed.

```sh
python3 -B scripts/media_fixtures.py media
zig build test-media -j1 -Dmedia=media/test.iso
zig build test-media -j1 -Dmedia=media/test.ntfs -Ddata-fs=ext4
zig build test-media -j1 -Dmedia=media/test.iso -Dext4=false
```

Repeat with each architecture. The runner checks the copied data,
read-only behavior and source digest, then inspects a temporary data
disk after shutdown. Select the destination with `-Ddata-fs`. Use `zig build run` for your own images. The
fixture test expects the generator's exact file names and contents.

## Comparing installations

Use [platform_matrix.py](../../scripts/platform_matrix.py) with one or
more named profiles. Each takes the directory containing the three QEMU
executables and the directory containing the matching EDK2 images. The
two directories can come from different packages to isolate an emulator
or firmware change. Run from the checkout with no other local builds
or guests active.

```sh
python -B scripts/platform_matrix.py --compare --profile older /opt/old/bin /opt/old/share/qemu --profile newer /opt/new/bin /opt/new/share/qemu
```

The script prints a fresh directory under `zig-out/platforms/`. Keep
`report.json` with the logs. It identifies each executable, QEMU version,
code and template digest, flash bank size, CPU and device records,
interrupt bindings, suite counts and boot times. A generated bank has
no source digest. If a step fails, inspect its log and the last completed
step in the partial report.

Each profile runs serially with `-j1` and its own disposable FAT32 disk for
file exchange. RISC-V, Arm and x86 each save a text record and a local
executable. Each guest then reads all three records, runs its own copy
and must get the wrong-format diagnostic for the two foreign images.
All six boots include offline integrity checks. Each architecture also
runs `test-msix`, `test-services` and `test-qemu`. The latter retains **both** boots in one
log, including the interrupted transaction, replay and final disk check.
The script verifies the order and completeness of the archived reports
in addition to the runner's checks on live guest output.

With `--compare`, supply exactly two profiles. Each target must have
distinct QEMU release numbers, executable hashes and firmware code
hashes. Each guest reads the disk without changing a byte. The runner
then boots each emulator with the other profile's firmware for
`test-msix`. The two profiles take 48 boots in total. Omit `--compare`
to test a single installation or use the same emulator twice.

Copy the whole report directory to recheck the evidence offline.
Replace `RUN` below with the directory printed by the runner.

```sh
python -B scripts/platform_matrix.py --verify zig-out/platforms/RUN/report.json
```

Verification checks log hashes, CPU and device records, suite counts,
service setup and restore, and disk digests. It requires neither QEMU nor
the original firmware. The hashes detect accidental changes. Keep a
trusted copy of the report when sharing logs. A compiler input read
failure before launch can be retried up to three times. The runner keeps
those logs alongside the successful one and never retries a failed guest.
