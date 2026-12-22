# AGENTS.md — Cater Kernel Engineering Handbook

This document defines the architectural invariants, coding rules, build/test gates, and Git workflow that all human contributors and AI coding agents **must** obey when working in the **Cater** repository.

## 1. Architectural Vision & Invariants

Cater is a **64-bit, multi-architecture operating system kernel** written in **Zig 0.17.1**, initially targeting **RISC-V 64 (`riscv64`, S-mode)** on QEMU (`virt`) while preserving clean abstraction boundaries for `x86_64`, `aarch64`, and `loongarch64`.

### Non-Negotiable Design Rules

1. **Strict Layered Dependencies (Top-Down Only)**:
   - **Layer 0 (`src/abi/`, `src/lib/`, `src/boot/`, `src/hal/`)**: Shared kernel/user ABI (`cater_abi`), pure freestanding utilities, boot protocol translation (`Limine` -> neutral `BootInfo`), and compile-time verified CPU/ISA HAL (`hal/arch/<arch>`).
   - **Layer 1 (`src/ke/`)**: Microkernel core (per-CPU context, synchronization, lock hierarchy, scheduler with `satp` switching and SMP `on_cpu` reaping barrier, monotonic time, structured logger, panic unwinder).
   - **Layer 2 (`src/mm/`, `src/ob/`, `src/ipc/`)**: 3-tier memory subsystem (Buddy PMM + `PageFrame` DB, Slab heap, VMAR/VMO, per-process CoW `AddressSpace`, permanent `SUM=0` HHDM `usercopy`), unified reference-counted `ObjectHeader`, capability `Rights` & generation-tagged `HandleTable`, and bidirectional `Channel` IPC.
   - **Layer 3 (`src/drivers/`, `src/subsystems/`)**: Runtime-discovered platform/peripheral drivers (via `libfdt` DTB, including NS16550A RX through PLIC, APLIC or APLIC-IMSIC) behind VTable interfaces, plus modular in-kernel executive subsystems (`subsystems/procfs/` process inspection, `subsystems/vfs/` VFS + `FileObject` and `subsystems/proc/` `Process`, `FdTable`, W^X ELF64 loader).
   - **Layer 4 (`src/personalities/`)**: Dual coexisting syscall ABI personalities (`posix` upstream Linux `riscv64` ABI `< 0xCA7E_0000` and `native` Cater Object/Handle/Channel ABI `>= 0xCA7E_0000`).
   - **Userspace (`user/lib/`, `user/apps/`)**: Standalone U-mode binaries cross-compiled into `initrd.tar`; strictly forbidden from importing internal kernel packages (may import only `std` and `cater_abi`).
   - Lower layers **never** import higher layers directly; upward notifications use callbacks, VTables, or trap dispatch hooks.

2. **Zero Architecture Leakage into Core Kernel**:
   - `builtin.cpu.arch` is **strictly forbidden** inside `src/ke/`, `src/mm/`, `src/ob/`, `src/ipc/`, `src/subsystems/`, and `src/personalities/`.
   - All CPU-specific operations (CSRs, page table formats, context switching, trap vectors, Per-CPU register binding, IPIs) reside under `src/hal/arch/<arch>/` and are statically verified at compile time by `src/hal/hal.zig`.
   - Never hardcode board MMIO addresses (such as QEMU `virt` UART `0x1000_0000` or PLIC `0x0C00_0000`) inside `src/hal/arch/`; discover platform peripherals dynamically via `src/drivers/bus/fdt.zig`.

3. **64-Bit Higher-Half + HHDM**:
   - Kernel executes in the higher half (`0xFFFF_FFFF_8000_0000` on `riscv64` with `.code_model = .medany`).
   - All usable physical RAM is linearly mapped via the Higher-Half Direct Map (HHDM). Always use strongly typed `mm.PhysAddr` and `mm.VirtAddr` rather than raw `usize` / `u64` integers.

4. **Day-1 SMP Concurrency & Lock Ordering**:
   - Never introduce unprotected mutable global state.
   - Respect the strict 7-rank lock order defined in `docs/concurrency-and-smp.md` and `src/ke/sync/lock_order.zig`:
     1. Sleepable `Mutex` (thread context only, `spinlock_depth == 0`, IRQs enabled)
     2. VMAR / AddressSpace lock
     3. Object & `HandleTable` lock (`IrqSpinLock`)
     4. IPC `Channel` lock (`IrqSpinLock`)
     5. Slab / Buddy PMM lock (`IrqSpinLock`)
     6. Scheduler `RunQueue` lock (`IrqSpinLock`, ordered by ascending `cpu_id` when locking two CPUs)
     7. Diagnostic / Console sink lock (`IrqSpinLock`, leaf lock; bypassed lock-free during panic)
   - Never sleep, block, or acquire a `Mutex` while holding any `SpinLock`/`IrqSpinLock`.

5. **Pragmatic Reuse of Proven Dependencies**:
   - External wheels are pinned by exact commit hash in `build.zig.zon` (`limine`, `flanterm`, `dtc/libfdt` and the BusyBox and Alpine musl fixtures).
   - C dependencies must be completely wrapped inside safe, idiomatic Zig modules (`src/drivers/bus/fdt.zig`, `src/drivers/video/fb_console.zig`). Raw C pointers must never leak into kernel core packages.

## 2. Zig 0.17.1 Conventions & Code Style

- **Formatter**: `zig fmt` is canonical and non-negotiable. Run `zig build fmt` before committing and verify `zig build fmt-check`.
- **Line Endings**: LF (`\n`) everywhere (enforced by `.editorconfig` and `.gitattributes`).
- **Naming**:
  - Types & namespaces returning types: `PascalCase` (`PageFrame`, `VmObject`, `HandleTable`).
  - Functions & methods: `camelCase` (`allocPages`, `switchContext`, `takeForTransfer`).
  - Variables, fields, constants, files, directories: `snake_case` (`ref_count`, `boot_info.zig`).
- **Zig 0.17.1 Specifics**:
  - Prefer `std.lang` over deprecated `std.builtin`.
  - Use lowercase calling conventions: `callconv(.c)`, `callconv(.naked)`.
  - Use `std.debug.FullPanic(fn ([]const u8, ?usize) noreturn)` for root panic wiring.
  - Use intrusive `std.DoublyLinkedList` (`Node` + `@fieldParentPtr`) and `std.Treap` for zero-allocation kernel lists and interval trees.
  - Use unmanaged `std.ArrayList(T)` (`.empty`) and `std.bit_set.Static` / `std.bit_set.Dynamic`.
  - Disable floating-point and vector extensions (`-f`, `-d`, `-v`) in the kernel target and confine user F/D register saves and restores to the RISC-V HAL trap assembly. Reserve `x4` (`tp`) exclusively for Per-CPU context on `riscv64`.
- **Documentation & Comments (100% English)**:
  - Every `.zig` file must begin with a `//!` module doc comment stating responsibility, layer, and concurrency/safety invariants.
  - Every `pub` symbol must have a concise `///` doc comment.
  - Inline comments explain *why* (hardware semantics, memory ordering, lock assumptions), never restate trivial code.
  - All documentation under `docs/`, `AGENTS.md`, `README.md`, code comments, log strings, and Git commits must be in English (`README.zh-CN.md` is the sole Simplified Chinese document).

## 3. Build, Test, and Verification Commands

| Command | Purpose |
| :--- | :--- |
| `zig build` | Compile the host `fatcheck` tool, `cater.elf`, 51 U-mode programs (47 Cater apps, two Linux probes and two BusyBox builds), the musl interpreter and two shared libraries, `initrd.tar`, and GPT+FAT32 UEFI disk image (`zig-out/img/cater-riscv64.img`). |
| `zig build -Duser-symbols=timeout` | Retain debug information for a named Cater user program in the boot archive. |
| `zig build fmt` | Format all Zig files in place (`build.zig`, `src/`, `tools/`, `user/`). |
| `zig build fmt-check` | Verify zero formatting diffs (CI & pre-commit gate). |
| `zig build test` | Run native host unit tests (`tools/mkimage.zig`, `tools/mktar.zig`, `src/abi/*`, `src/lib/*`, Buddy PMM, Slab, `HandleTable`, VFS component walks, link handling, procfs keys, record layouts, CPU ranges, directory entry validation, FAT32 moves, timestamp encodings, ten journaled mutations, resize boundaries, fault injection, journal replay, read-only recovery projections and corruption diagnostics, interface names, route selection, network procfs records, netlink framing, full-capacity routing dumps, SDK route decoding, IPv4, IPv6 address and scope parsing, neighbor discovery, address lifetimes, MLD timers, ICMPv6 errors, UDPv6 and TCPv6 checksums, MSS defaults, A and AAAA questions, bracketed HTTP authorities, loopback routing, local UDP errors, UDP port reuse, multicast filters, IGMP host timers, private Ethernet frames, alias isolation, UDP, DHCP, DNS, TCP, IPv4 socket addresses, UDP port allocation, peer filtering, packet queues, ICMP error matching, ancillary data layout, option validation, queue overflow reporting and packet metadata, TCP flow isolation, loss recovery, congestion control, RTT estimation, stream reassembly, passive handshakes, listener backlogs, deferred FIN, nonblocking UDP resolution, socket timeouts, poll events, notification filtering and deadlines, HTTP request parsing, ELF interpreter paths, dynamic table boundaries, pinned fixture selection, process and thread signal selection, futex key isolation, ordered boot reports, local address lengths and indexes, diagnostic name escaping, credential layout, event ABI, UTC conversions across 400 years, clock selection, absolute timer phase, date parsing, timer allocation and signal overruns, resource ceilings, mapping projections, stack sizing, memory snapshots, file-size clipping, limit pairs, runtime accounting, CPU time buckets, load averages, system record layouts, monitor arguments and rounding, weighted dispatch, scheduling attributes, priority arguments, nice ceilings, CPU masks, taskset syntax, thread records, layer import checks, CPU clock IDs, resource aggregation, process snapshots, terminal line editing, terminal snapshots, output rings, packet status, raw input timers, recording options, timing records, playback bounds, eight-stage shell pipelines, pipe reservations, resize and copy boundaries, serial scripts, wait selectors and status conversion, signal reservations, select sets, timeout parsing, boot partition capacity and timer arithmetic, weak object promotion, cache manifest retention, entropy completion validation, buffer ownership, PCI selectors, BAR sizing, resource placement, bridge windows, bus number exhaustion, fragmented ranges, register rollback, supervisor interrupt contexts, trigger validation, IMSIC file bounds, controller operations, IRQ sampling, MSI-X capability bounds, vector rollback and mixed device routes). |
| `zig build fatcheck -- --json cater-data.img` | Inspect an offline data disk without writing it. Stop QEMU first. Use [the installed executable](README.md#checking-a-data-disk) for exact exit codes. |
| `zig build test-qemu` | Boot 4-hart QEMU twice on a temporary data disk with a 120-second monotonic watchdog per boot. Verify 8 kernel suites, 228 user suites, range copies, splice, pipe capacity and atomic vectors, eight-stage pipelines, transfer rollback, file and pipe commands, external interrupt routes and claim counts, PCI memory and bus ownership, ordered topology, IRQ routes and verbose queries, Linux routing sockets, musl enumerators, multipart queries, port ownership, concurrent readers, output rollback, BusyBox ip, route diagnostics, link snapshots, device selection, interface queries, BusyBox network commands, bound dual-family services, IPv6 discovery, address snapshots, scoped UDP, native and Linux TCP, dual-family services, concurrent clients, A and AAAA fallback and command output, UDP group options, socket sharing, multicast pressure, group commands, local ICMP, UDP and TCP with NIC counter isolation, alias binding, queue overflow, listener saturation, epoll backpressure, half-close, resets, eight concurrent transfers, file timestamps, statx and utimensat, retained and racing file descriptions, shared mapping writeback, recursive timestamp copies, FAT32 creation and modification across reboot, a fixed leap day, hardware and software clocks, real-time deadlines, UTC formatting, live top, system snapshots, pinned CPU workers, per-core load, memory pressure, shared FAT32 cache accounting, concurrent process creation, native monitoring tools and BusyBox top, free, uptime and nproc, procfs process and thread snapshots, retained exit records, descriptor reuse, terminal reopens, BusyBox process tools, recorded shell jobs, terminal resize, binary replay, BusyBox timing exchange, output limits, FAT32 recordings across boots, pseudoterminal allocation, sessions, packet mode, flow control, descriptor passing, concurrent bidirectional I/O, blocked hangup, tty diagnostics, BusyBox recording, normal, batch and idle policies, nice limits, weighted CPU shares, remote priority updates, explicit pthread scheduling, CPU affinity, concurrent migrations and updates, directed timers across moves, blocked and stopped threads, task snapshots, taskset, mapping rollback, private data and address ceilings, stack sizing, memory snapshots, six-thread allocation races, native launch and BusyBox ulimit, descriptor, file, task, signal and CPU limits, concurrent append, positional vectors, BusyBox softlimit, guarded per-CPU interrupt stacks, interval and POSIX timers, targeted signals, CPU sleeps, CPU budgets, process and thread clocks, memory peaks, file and CoW faults, child accounting, vfork, parent death, posix_spawn, BusyBox time, scripted serial input, foreground handoff, terminal modes, background stops, pipeline resume, group and session transitions, group signals, waitid, concurrent reaping, orphaned jobs, process snapshots, grouped timeouts, Linux signal descriptors, select and pselect, signal forwarding and timeout escalation, Linux event counters, timer overruns, epoll delivery, nested waits, descriptor transfer and thread wakeups, abstract and pathname local sockets, listener teardown, concurrent connects, address copy rollback, atomic socket unlink, local streams and records, file descriptor passing, peer and sender credentials, receive rollback, timed interruption, `fdcat`, UDP control messages through the SDK and both musl runtimes, four-hart pthread synchronization, TLS, cancellation, futex wait, wake and requeue, robust ownership, thread groups, shared file faults, guarded SDK stacks, channel cancellation, dynamic musl startup, shared libraries, TLS, RELRO, mapping protection, VirtIO entropy on normal and rate-limited devices, per-exec startup data, Linux signal delivery and return, interrupted I/O, BusyBox shell scripts, static musl startup, TLS and floating-point isolation, BusyBox file transfers across reboots, live resizing, demand paging, remote invalidation, dirty eviction, directory descriptors across moves and fork, recursive copy, comparison, traversal and cleanup across reboots, FAT32 recovery with offline checks before staging, before recovery and after cleanup, stable renames, shared mappings and writeback, VirtIO-MMIO v1/v2, two DHCP subnets, DNS, 16 concurrent TCP clients, four simultaneous verified TCP transfers, forked server stack reuse, `netstat`, `netstat -t` and `netstat -x`, POSIX TCP and UDP sockets on host loopback port 53535, nonblocking I/O, `fcntl`, `ppoll`, inbound TCP and both `echod` modes on TCP port 53536, connected and batched UDP, TCP DNS fallback, the UDP client and echo service on UDP ports 53536 and 53537, idle wait counters, TCP messages and partial batches, concurrent TCP and UDP echo under backpressure with pipe control, and clean `sifive_test` exits. |
| `zig build test-links` and `zig build test-links -Dvirtio-pci=true` | Check [route queries](README.md#route-queries) without Ethernet and on [two independent networks](README.md#multiple-network-interfaces) under both musl runtimes. Verify DHCP, SLAAC, scope and source selection, overlapping ports, multicast isolation, packet information, concurrent traffic, BusyBox reports and shared PCI interrupts. |
| `zig build run -Dnet-links=4` with `netinfo -a`, `netinfo -r -a`, `ping -I eth3`, `busybox ip addr`, `dynamic-test --links-records` and `musl-test --netlink-routes` | Check all four [Ethernet links](docs/vfs-and-drivers.md#multiple-ethernet-links), routing tables and retained counters. |
| `zig build test-ipv6` and `zig build test-ipv6 -Dvirtio-pci=true` | Verify [IPv6 addressing and datagrams](README.md#ipv6-addresses-and-datagrams) using an independent Ethernet peer. Check DAD, SLAAC, router and neighbor discovery, MTU, UDP checksums, direct and routed traffic, cold sends, failed resolution, ICMPv6 echo, MLDv1, incoming and outgoing streams, MSS, retransmission, DNS over both transports and HTTP with both forms of the Host field. Run both musl clients and check `netstat -6t`. |
| `zig build test-groups` and `zig build test-groups -Dvirtio-pci=true` | Check [broadcast and multicast](README.md#broadcast-and-multicast) with both musl clients and a private Ethernet peer. Verify DHCP, TTLs, checksums, IGMP queries, reports and leaves, local copies and `netstat -g`. |
| `zig build run -Dvirtio-net=false` with `ping localhost`, `netinfo`, `musl-test --loopback-pressure` and `dynamic-test --loopback-race` | Inspect [IPv4 loopback](README.md#ipv4-loopback) and test connections and backpressure without Ethernet. |
| `zig build test-qemu -Dclock=firmware` and `zig build test-qemu -Dclock=uptime` | Check [clock fallback](README.md#wall-clock), absent RTC nodes and absolute deadlines on both boots. |
| `zig build run` with `touch -d 2000-02-29 /tmp/demo`, `cp -p /tmp/demo /data/demo`, `stat /data/demo`, `musl-test --file-time-race` and `dynamic-test --fat-times` | Check [file timestamps](README.md#file-timestamps), concurrent updates and disk precision. |
| `zig build run` with `date --rtc`, `busybox hwclock -ru`, `musl-test --wall-clock` and `dynamic-test --wall-timers` | Compare UTC and elapsed clocks and verify timer delivery. |
| `zig build test-qemu -Dvirtio-rng=false` | Verify both boots without an entropy source. Check missing nodes, absent `AT_RANDOM` and `ENODEV` for nonempty `getrandom` requests. |
| `zig build test-qemu -Dirq=aplic` and `zig build test-qemu -Dirq=imsic -Dimsic-guests=3 -Dvirtio-pci=true` | Verify [interrupt delivery](README.md#interrupts) with APLIC direct targets and supervisor IMSIC files. Check `irqstat -d 100ms -n 3`, `cat /proc/interrupts` and `zig build test-links -Dirq=imsic -Dvirtio-pci=true -Dmsix=false` for shared lines. |
| `zig build test-msix` and `zig build test-pci -Dirq=imsic -Dimsic-guests=3` | Check [PCI interrupt modes](README.md#pci-interrupt-modes) on a direct NIC, through nested bridges and across four NICs. Verify shared pins, single-vector devices, queue binding and dedicated claim counts. |
| `zig build test-pci` and `zig build test-pci -Doptimize=safe -Dvirtio-rng=false` | Verify [PCI bus and memory assignment](docs/vfs-and-drivers.md#enumeration-and-resource-ownership) with cleared VirtIO BARs on the root bus and behind three unnumbered bridges. Check the retained sibling, route depth, forwarding windows, device access, IRQ routing, persistence and `lspci -v`. |
| `zig build test-qemu -Dvirtio-pci=true` | Use modern VirtIO-PCI disks and entropy. Test direct and bridged PCI Ethernet. Check the userspace PCI inventory. |
| `zig build run` with `taskset 2 nice -n 5 chrt -bR 0 ps -L -p 0`, `musl-test --sched-stats` and `dynamic-test --priority` | Inspect [scheduling policies and priority](README.md#scheduling-and-priority), measure weighted shares and verify nice ceilings. |
| `zig build run` with `taskset -c 0,2 threads 8`, `ps -L -t`, `musl-test --migrate` and `dynamic-test --affinity-race` | Check [CPU affinity](README.md#cpu-affinity), migrations and concurrent updates. |
| `zig build run` with `ps -t -m`, `prlimit --stack=131072: ps -m -p 0`, `musl-test --vm-limits` and `dynamic-test --vm-race` | Inspect [memory limits](README.md#memory-limits) and verify concurrent mapping charges. |
| `zig build run` with `prlimit -p 1 --nofile`, `prlimit --nofile=8: prlimit --nofile` and `dynamic-test --cpu-limits` | Inspect [resource limits](README.md#resource-limits) and check command isolation. |
| `zig build run` with `timeout --cpu 100ms busybox sleep 0.35`, `musl-test --timer-life` and `dynamic-test --cpu-sleep` | Verify [process timers](docs/userspace-and-syscalls.md#interval-and-posix-timers), CPU budgets and signal delivery. |
| `zig build run` with `time -v threads 8`, `ps -t`, `musl-test --cpu-clocks` and `dynamic-test --spawn` | Check [CPU and resource usage](README.md#cpu-time-and-resource-usage) and shared-image process launch. |
| `zig build run` with `top -b1n2 -d 100ms`, `free -h`, `vmstat 200ms 4`, `musl-test --system-memory` and `dynamic-test --system-cpu` | Inspect [system monitoring](README.md#system-monitoring), per-CPU usage and shared file cache counts. |
| `zig build run` with `pfiles -v 1`, `busybox ps -T -o pid,ppid,etime,comm,args`, `musl-test --proc-life` and `dynamic-test --proc-race` | Check [process inspection](README.md#process-inspection), retained records and descriptor reuse. |
| `zig build run` with `script -qet /tmp/t /tmp/log -- tty -v`, `scriptreplay --check /tmp/t /tmp/log`, `musl-test --recording` and `dynamic-test --record-io` | Exercise [recording and playback](README.md#recording-a-terminal-session) and check terminal restoration. |
| `zig build run` with `tty -v`, `busybox script -q -c 'tty -a' /tmp/session`, `musl-test --pty-jobs` and `dynamic-test --pty-pressure` | Inspect [pseudoterminal sessions](README.md#pseudoterminals), foreground handoff and duplex I/O. |
| `zig build run` with `echo Cater \| tee /tmp/a \| cat \| tee /tmp/b \| cat`, `cmp /tmp/a /tmp/b`, `musl-test --transfer-interrupt` and `dynamic-test --transfer-tcp` | Verify [file and pipe transfers](README.md#file-and-pipe-transfers), live pipe sizes and short stream transfers. |
| `zig build run` with `cat \| cat`, Ctrl+Z, `jobs`, `bg`, `wait`, `fg` and Ctrl+C | Exercise [terminal and shell jobs](README.md#terminal-and-shell-jobs). Check `busybox tty`, `busybox stty -a`, `musl-test --terminal` and `dynamic-test --terminal-jobs`. |
| `zig build run` with `ps`, `setsid -w ps -s 0`, `musl-test --groups` and `dynamic-test --waitid` | Inspect [process groups and sessions](README.md#process-groups-and-sessions) and verify child transitions. |
| `zig build run` with `timeout -v -k 200ms 100ms busybox sleep 5`, `musl-test --signalfd` and `dynamic-test --timeout` | Verify [timed commands](README.md#timed-commands), signal records and forwarding. |
| `zig build run` with `events 10 5`, `musl-test --epoll` and `dynamic-test --epoll-wait` | Measure [timer deadlines and eventfd round trips](README.md#event-descriptors) and check multiplexed waits. |
| `zig build run` with `fdcat --send @demo /etc/motd \| fdcat -v --listen @demo` and `netstat -x` | Try [local socket handoff](README.md#local-sockets) and inspect live local endpoints. |
| `zig build run` with `threads 8`, `musl-test --threads` and `dynamic-test --futex` | Inspect [thread IDs and CPU assignment](README.md#threads) and exercise musl synchronization. |
| `zig build run` with `mv`, `sync`, `truncate` and `mmap` in the guest | Exercise [persistent file operations](README.md#moving-and-editing-files) on the interactive data disk. |
| `zig build tcp-echo` | Run a host echo peer on `127.0.0.1:53538` for guest `tcp` transfers and `tcp --bench`. |
| `zig build run -Decho-port=53536 -Dudp-port=53537` | Forward both loopback ports for `muxd`. Press `q` in the guest to stop accepting and drain active clients. |
| `zig build run -Decho-port=53536` | Forward host loopback port 53536 to guest TCP port 2222 for `echod`. |
| `zig build run -Dudp-port=53537` | Forward host loopback port 53537 to guest UDP port 2223 for `udpechod`. |
| `zig build run` | Launch interactive QEMU (`-machine virt,acpi=off -smp 4`) booting PID 1 `/bin/init` -> `/bin/sh` with `bochs-display` Flanterm output and interrupt-driven stdio serial. |
| `zig build prune` | After builds stop, retain at least two local copies per image, initrd, kernel, app and host tool. Include Zig's local configuration program and the cache cleaner. Reserve as many test binaries as test roots for both naming conventions. Preserve the running cleaner and compiler outputs with live manifests. Retire matching objects and debug files with each removed binary and invalidate retired archive steps. Use `zig build prune -- --dry-run` for a preview. |
| `zig build setup-hooks` | Point Git `core.hooksPath` to `scripts/git-hooks` so `pre-commit` checks formatting automatically. |

## 4. Git Development Workflow

- **Maintain [docs/roadmap.md](docs/roadmap.md) after every task.** Update it in the same branch before merging any feature, fix, documentation change or milestone. Record the implemented scope, verification performed, pending checks and remaining limitations. Mark a milestone complete only after the applicable gates pass. Keep partially implemented and planned work separate, and link related documentation instead of duplicating the roadmap.
- End each milestone report with the proposed next milestone, its tasks and how to verify them. Distinguish planned work from completed functionality.
- Plan each milestone around a complete area of functionality. Group closely related work into one deliverable covering the kernel, ABI, SDK, practical commands, diagnostics, error handling, documentation and end-to-end tests as applicable. Keep the individual changes as atomic commits on the same branch.
- Refactor the owning layer when the existing architecture obstructs a feature. Large changes are welcome when they simplify the design, preserve the layer boundaries and include regression coverage.
- Run incremental checks locally and merge each complete milestone into `main` once after verification. The maintainer has authorized pushing `main` after each merge. For intermediate milestones include `[skip ci]` in the merge message. Omit it on the final merge of a major module after combined acceptance and check the hosted results. Keep all CI jobs enabled.
- After each validation cycle, remove obsolete generated files and temporary logs. Run `zig build prune` with other builds stopped. Preserve the interactive `cater-data.img`, pinned packages, local tools, Git history and user files.
- Create each topic branch from `main`. Use a prefix that describes the work, such as `feat/`, `fix/`, `docs/`, `refactor/` or `test/`. Omit tool and agent names from branch prefixes.
- Keep commits atomic and follow **Conventional Commits** in English:
  - `feat(mm): implement intrusive buddy physical frame allocator`
  - `fix(hal/riscv64): preserve sscratch when trapping from S-mode`
  - `docs: document 7-rank SMP lock hierarchy`
- Never commit unformatted code or broken builds. Before merging into `main`, verify:
  1. `zig build fmt-check`
  2. `zig build test`
  3. `zig build test-qemu` (whenever kernel sources are modified)
- Merge completed milestone branches into `main` with `--no-ff` (`git merge --no-ff <branch>`) so the repository history preserves clear milestone boundaries.
- Push only the verified `main` branch to `origin` under this authorization. Do not force-push or publish work in progress.
