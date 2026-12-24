# Milestones M1–M81

## Milestone map

The map groups completed work by area. The [checklist](#completed-milestones) lists individual milestones in order. Unscheduled work stays in the [backlog](../roadmap.md#open-work).

```mermaid
flowchart TB
    subgraph base["Kernel and hardware"]
        direction TB
        core["✓ M1–M6<br/>Boot, memory, SMP and IPC"]
        user["✓ M7–M12<br/>Userspace and system calls"]
        disk["✓ M13–M14<br/>Persistent storage"]
        pci["✓ M61–M64<br/>PCI resources and interrupts"]
        arm["✓ M69<br/>AArch64 on QEMU virt"]
        pc["✓ M70<br/>x86-64 on QEMU Q35"]
        matrix["✓ M71, M79<br/>Platform compatibility"]
        core --> user --> disk --> pci --> arm --> pc --> matrix
    end
    subgraph runtime["Linux and process services"]
        direction TB
        linux["✓ M31–M35<br/>Linux binaries, signals and threads"]
        local["✓ M36–M42<br/>Sockets, events and job control"]
        cpu["✓ M43–M48<br/>Timers, limits and scheduling"]
        monitor["✓ M49–M54<br/>Terminals, monitoring and clocks"]
        services["✓ M72, M77<br/>Service supervision and dependencies"]
        gnu["✓ M73, M78<br/>GNU runtime and thread operations"]
        linux --> local --> cpu --> monitor --> services --> gnu
    end
    subgraph io["Storage and networking"]
        direction TB
        net["✓ M15–M26<br/>Ethernet, TCP, UDP and servers"]
        fs["✓ M27–M30<br/>FAT32, mappings and recovery"]
        ipv6["✓ M55–M60<br/>IPv4, IPv6 and routing"]
        files["✓ M65–M67<br/>Transfers, locks and file watches"]
        logs["✓ M68<br/>System logs"]
        ext["✓ M74–M76<br/>Ext and FAT volumes, Unix links"]
        media["✓ M80<br/>Read-only ISO and NTFS imports"]
        temporary["✓ M81<br/>Volatile ext2 and sparse files"]
        net --> fs --> ipv6 --> files --> logs --> ext --> media --> temporary
    end
    classDef complete fill:#e2f6eb,stroke:#218559,color:#103d2a
    class core,user,disk,pci,arm,pc,matrix,linux,local,cpu,monitor,services,gnu,net,fs,ipv6,files,logs,ext,media,temporary complete
```

## Completed milestones

### Kernel foundation

- [x] **M1 — Tooling.** Pinned dependencies, formatting checks, CI and a Zig GPT/FAT32 UEFI image builder.
- [x] **M2 — Boot and diagnostics.** Limine hands off a neutral `BootInfo`. Serial and framebuffer logs, panic backtraces and symbol lookup aid debugging.
- [x] **M3 — Hardware abstraction.** RISC-V traps, SBI calls, a 100 Hz timer and device-tree discovery of the UART, PLIC and shutdown device.
- [x] **M4 — Memory.** Typed addresses, frame tracking, buddy and slab allocation, Sv39/Sv48 page tables, W^X and VM objects and regions.
- [x] **M5 — SMP.** Four harts, per-CPU state, IPIs, ranked locks, wait queues, guarded stacks and preemptive scheduling.
- [x] **M6 — Objects and IPC.** Reference-counted objects, capability rights, generation-tagged handles, bidirectional channels and SMP kernel self-tests.

### Userspace and system calls

- [x] **M7 — Isolation.** Shared ABI, user trap entry, process page tables, copy-on-write memory and user copies with `SUM=0`.
- [x] **M8 — Files and console.** USTAR initrd, interrupt-driven input, VFS, tarfs, ramfs, devfs and pipes.
- [x] **M9 — Processes.** W^X ELF loading, file descriptors, fork, exec, wait, safe reaping and containment of user faults.
- [x] **M10 — System calls.** Linux RISC-V syscall subset and Cater native capability, memory, IPC and spawn APIs.
- [x] **M11 — User programs.** Standalone SDK, PID 1, shell pipelines, basic tools and the initial seven user integration suites.
- [x] **M12 — Engineering documentation.** [Process and syscall contracts](../userspace/overview.md) and [VFS and driver design](../subsystems/filesystem.md).

### Storage, buses and networking

- [x] **M13 — Persistent storage.** VirtIO block devices, writable FAT32 at `/data`, redirection, append and removal across reboots.
- [x] **M14 — Directories and long names.** Growing directories, nested paths, quoted UTF-8 names, `mkdir` and `rmdir`.
- [x] **M15 — Ethernet and IPv4.** VirtIO-MMIO v1/v2, ARP, ICMP echo, `netinfo` and `ping`.
- [x] **M16 — PCIe and VirtIO-PCI.** Firmware-configured ECAM buses, bridge traversal, INTx routing, PCI storage and networking, and `lspci`.
- [x] **M17 — UDP, DHCP and DNS.** A bounded UDP request and reply API, dynamic IPv4 leases, renewal, rebinding, DNS A records, `nslookup` and hostname support in `ping`.
- [x] **M18 — TCP client.** Active IPv4 connections, ordered stream reads and writes, bounded retransmission, timeouts, half-close, [native stream handles](../userspace/native-abi.md#tcp-stream-handles) and the `httpget` command.
- [x] **M19 — Socket descriptors.** [IPv4 stream sockets](../userspace/sockets.md#ipv4-stream-sockets) support `socket`, `connect`, `read`, `write`, `writev`, `shutdown` and `close`. Duplicated and inherited descriptors share the stream. `httpget` now uses this API.
- [x] **M20 — UDP sockets.** [IPv4 datagram sockets](../userspace/sockets.md#ipv4-datagram-sockets) support `bind`, `getsockname`, `sendto`, `recvfrom` and `read`. Each bound port has its own queue. The DNS resolver uses these sockets and checks the reply source.
- [x] **M21 — Concurrent TCP clients.** Up to 16 native and POSIX clients share the interface with independent buffers, timers and cleanup. [Socket queries and receive timeouts](../userspace/sockets.md#socket-addresses-and-options) and [`netstat`](../userspace/native-abi.md#network-diagnostics) expose live state. DHCP startup now arms interrupts before sending and checks for missed receive notifications until a lease arrives.
- [x] **M22 — TCP servers.** [TCP listeners](../userspace/sockets.md#tcp-listeners) support `bind`, `listen`, `accept` and `accept4`. The SDK, `SO_ACCEPTCONN` and `netstat` expose the new operations and queue state. [`echod`](../guides/networking.md#tcp-echo-server) serves concurrent host clients through optional QEMU port forwarding.
- [x] **M23 — Nonblocking I/O.** [`fcntl` and `ppoll`](../userspace/files.md#descriptor-flags-and-readiness) cover descriptor flags and readiness. TCP and UDP support `SOCK_NONBLOCK`, including asynchronous TCP opens with `SO_ERROR`. [`echod`](../subsystems/networking.md#tcp-servers) serves multiple clients from one event loop and retains its optional `--fork` mode.
- [x] **M24 — UDP services and DNS.** [Connected UDP](../userspace/sockets.md#connected-udp) supports peer selection, source filtering, disconnect, shutdown, error reporting and shared state across aliases. [Vector and batch I/O](../userspace/sockets.md#vectors-and-batches) preserves packet boundaries. The [UDP client and server](../guides/networking.md#udp-client-and-server) use the SDK. `netstat` shows peers and drops. The resolver retries matching truncated DNS responses over TCP.
- [x] **M25 — TCP reliability and throughput.** The [TCP transport](../subsystems/networking.md#tcp-client) pipelines segments, buffers out-of-order data and FIN, adapts the retransmission timer and recovers from loss with congestion and flow control. [`netstat -t`](../userspace/native-abi.md#network-diagnostics) shows per-connection counters. [`tcp` and the host echo peer](../guides/networking.md#tcp-transfers) support binary files, pipes and verified concurrent transfers. Forked servers also exercise [SMP stack reuse](../architecture/concurrency-and-smp.md#3-preemptive-kernel-thread-scheduler-kernelcoresched).
- [x] **M26 — Event-driven I/O and TCP messages.** [I/O waits](../architecture/concurrency-and-smp.md#io-waits-and-deadlines) cover sockets, pipes and UART input, including descriptor replacement, final close, shutdown and deadlines. The SDK supports [stream messages](../userspace/sockets.md#stream-messages) and per-thread wait counters. [`muxd`](../guides/networking.md#mixed-tcp-and-udp-server) serves TCP and UDP with pipe or console control.
- [x] **M27 — Persistent file operations.** [FAT32 recovery](../subsystems/filesystem.md#write-ordering-and-failures) covers moves, replacements, directory growth, file data and allocation updates. [File mappings and writeback](../userspace/files.md#file-mappings-and-writeback) support shared pages across opens and fork, private snapshots, page offsets, partial unmap, `fsync`, `fdatasync` and `msync`. [`mv`, `sync` and `mmap`](../guides/storage.md#moving-and-editing-files) expose the operations in Cater.
- [x] **M28 — Directory descriptors and file tools.** [Directory-relative calls](../userspace/files.md#directory-descriptors) resolve paths from open directories or the working directory. Both survive moves, including a parent moved by a forked child. `/tmp` now supports rename. [`cp`, `cmp` and `find`](../guides/storage.md#copying-and-comparing-trees) cover cross-mount copying, binary comparison and recursive traversal.
- [x] **M29 — Mapped file resizing and demand paging.** [Shared FAT32 pages](../architecture/memory-management.md#shared-file-pages) load on access and remain coherent across descriptors, mappings and fork. [Resizing](../userspace/files.md#changing-the-file-size) invalidates affected translations across CPUs. `truncate`, `ftruncate` and `mincore` are available in the SDK. The [shell tools](../guides/storage.md#resizing-and-probing-files) resize files and measure first access.
- [x] **M30 — Offline FAT32 integrity checks.** The [host checker](../guides/storage.md#checking-a-data-disk) validates boot records, both FATs, VFAT names, directory links, cluster ownership and exact file lengths. It [projects journal recovery](../subsystems/filesystem.md#offline-integrity-checks) without modifying the disk. Text and JSON reports distinguish clean, pending and corrupt volumes.

### Linux userspace

- [x] **M31 — Static musl and BusyBox programs.** The [Linux startup and syscall tests](../userspace/overview.md#static-linux-programs) run a statically linked C program and a pinned BusyBox 1.37.0 static PIE alongside the Cater tools. They cover TLS and floating-point isolation, argument limits, invalid images, signal masks, identity, terminal detection, creation masks, shared file positions, pipes and persistent copies.

- [x] **M32 — Linux signals and the BusyBox shell.** [Signal delivery](../userspace/processes.md#signal-delivery) covers handlers, alternate stacks, masks, queued values, interrupted I/O, safe return, stop and continue, child status and automatic reaping. The [BusyBox shell example](../guides/linux.md#static-linux-programs) uses a signal trap and external programs in a pipeline.

- [x] **M33 — VirtIO entropy and Linux startup.** The [VirtIO driver](../subsystems/drivers.md#8-virtio-entropy) supports MMIO v1, MMIO v2 and PCI. [Linux entropy calls](../userspace/overview.md#entropy-and-startup-data) include `getrandom`, read-only random devices, nonblocking reads, readiness and a fresh `AT_RANDOM` block on exec.

- [x] **M34 — Dynamic Linux programs.** The [ELF loader and Linux ABI](../userspace/overview.md#dynamic-linux-programs) launch the musl interpreter, a PIE with a startup dependency and a runtime plugin, and Alpine's dynamic BusyBox. The SDK adds positional reads and private page protection. The QEMU runner checks every suite marker in order.

- [x] **M35 — Linux threads and futexes.** Shared [process resources and per-thread signals](../userspace/processes.md#threads-and-futexes), SMP-safe [task reaping](../architecture/concurrency-and-smp.md#thread-lifetime), private and shared futexes, robust owner cleanup, [SDK joins and the threads command](../guides/linux.md#threads). Both musl probes run pthreads on four CPUs.

### Socket messages and local IPC

- [x] **M36 — IPv4 control messages.** [Per-send overrides and receive metadata](../userspace/sockets.md#udp-control-messages) work with UDP messages and batches. The [SDK and CLI](../guides/networking.md#udp-client-and-server) expose the original destination, interface, TTL, type of service, arrival time and receive queue overflows.
- [x] **M37 — Local socket pairs.** [Streams, datagrams and sequenced packets](../userspace/sockets.md#local-socket-pairs) carry bytes, file references and sender credentials. The [SDK and fdcat](../guides/networking.md#local-sockets) exercise transfers across fork. Group reservations protect descriptor publication across failed copies.
- [x] **M38 — Named local sockets.** [Abstract names and ramfs paths](../userspace/sockets.md#named-local-sockets) support queued streams, sequenced packets, addressed datagrams and passing open files across exec. [Socket inventory](../userspace/native-abi.md#network-diagnostics) and [fdcat](../guides/networking.md#local-sockets) expose the new operations.

### Linux event-driven I/O

- [x] **M39 — Linux event descriptors.** [Counters, timers and epoll](../userspace/files.md#event-descriptors) support nonblocking, edge-triggered, one-shot and timed operations with descriptor transfer. The [SDK](../../userspace/sdk/events.zig) drives both echo servers and the [events diagnostic](../guides/processes.md#event-descriptors).
- [x] **M40 — Signal descriptors and timed commands.** [Signal descriptors](../userspace/files.md#signal-descriptors), thread-directed queued values, select and pselect share the event I/O paths. [Timed commands](../guides/processes.md#timed-commands) forward signals and supervise one child. The boot image supports an optional named app with debug information.
- [x] **M41 — Process groups and sessions.** [Group membership and child waits](../userspace/processes.md#process-groups-and-child-waits) cover exec permissions, group signals, orphaned jobs and waitid. [Process tools](../guides/terminal.md#process-groups-and-sessions) add `ps`, `setsid` and group deadlines.
- [x] **M42 — Terminal and shell job control.** The [serial terminal](../userspace/terminal.md#terminal-control) supports foreground groups, mode changes, line editing and raw input. The [shell](../guides/terminal.md#terminal-and-shell-jobs) manages pipelines, job signals, suspended settings and grouped timeouts.

### CPU time and timers

- [x] **M43 — CPU time and resource usage.** [Thread and process clocks](../userspace/processes.md#cpu-time-and-resource-usage), `getrusage`, `times` and child waits report CPU time, peak memory, faults and switches. [`time` and `ps -t`](../guides/processes.md#cpu-time-and-resource-usage) use the new ABI. [Shared process images](../userspace/processes.md#process-launch) support `vfork`, musl `posix_spawn` and both BusyBox `time` applets.

- [x] **M44 — Interval and POSIX timers.** [Signal timers](../userspace/processes.md#interval-and-posix-timers) cover alarms, periodic deadlines, process and thread clocks, overruns, CPU sleeps, lifecycle and [command CPU budgets](../guides/processes.md#timed-commands). Each CPU uses a [guarded interrupt stack](../architecture/concurrency-and-smp.md#3-preemptive-kernel-thread-scheduler-kernelcoresched). Local and hosted acceptance passed for M43–M44.

### Resource limits

- [x] **M45 — Process resource limits.** [Linux resource calls](../userspace/processes.md#resource-limits) and [`prlimit`](../guides/processes.md#resource-limits) control descriptor numbers and transfers, file sizes, task creation, signal reservations and CPU time. Positional file operations support vector offsets and append overrides. RAM and FAT32 writes check the size at the point of append.

- [x] **M46 — Memory limits and reporting.** [Mapping budgets](../architecture/memory-management.md#mapping-budgets) enforce address, writable private data and launch stack limits across both ABIs. [`ps -m`](../guides/processes.md#memory-limits) reports mapped, resident, data, stack and peak usage in KiB. [Program launch](../userspace/processes.md#memory-limits) rejects oversized images and arguments before replacing the caller.

### CPU scheduling

- [x] **M47 — CPU affinity and migration.** [Per-thread masks](../userspace/processes.md#cpu-affinity) cover Linux calls, fork, exec, spawn, pthreads and both musl builds. [`taskset` and `ps -L`](../guides/processes.md#cpu-affinity) control and inspect placement. A [two-stage handoff](../architecture/concurrency-and-smp.md#cpu-migration) keeps the old stack inactive before the destination can run a task. [Host checks](../architecture/overview.md#3-subsystem-boundaries) enforce kernel import direction.

- [x] **M48 — Scheduling policies and priorities.** [Weighted scheduling](../architecture/concurrency-and-smp.md#weighted-scheduling) supports normal, batch and idle policies. [Eleven Linux calls](../userspace/processes.md#scheduling-and-priority), `RLIMIT_NICE`, the SDK, `ps -L`, `nice`, `renice` and `chrt` cover task control, inheritance and diagnostics.

### Terminal sessions

- [x] **M49 — Pseudoterminals.** [Unix98 pairs](../userspace/terminal.md#pseudoterminals) support `/dev/ptmx`, numbered peers, independent controlling sessions, line editing, flow control, packet mode and blocking I/O. The [SDK](../../userspace/sdk/pty.zig) launches programs in a new session and [`tty`](../guides/terminal.md#pseudoterminals) inspects the devices. `/bin/sh -c` runs scripts through the pinned ash applet.
- [x] **M50 — Terminal sessions and recording.** [`script` and `scriptreplay`](../guides/terminal.md#recording-a-terminal-session) run nested shells, commands and pipelines in a new session, relay input, forward window changes, restore modes, capture output and replay [classic timing files](../userspace/terminal.md#recording-and-playback).

### Process and system monitoring

- [x] **M51 — Process inspection.** [Procfs](../userspace/processes.md#process-inspection) exposes process and thread records, initial arguments, limits, working directories, executable links and descriptor metadata. [`pfiles`](../guides/monitoring.md#process-inspection), the SDK and both BusyBox builds inspect live programs. Linux `sysinfo` supplies uptime, task count and memory for process tools.
- [x] **M52 — System monitoring.** [CPU meters](../architecture/concurrency-and-smp.md#system-accounting) preserve runtime across task exit and migration. [System files and the monitoring SDK](../userspace/processes.md#system-monitoring) expose CPU, interrupt, load, memory and file cache data. [`top`, `vmstat`, `free` and `uptime`](../guides/monitoring.md#system-monitoring) support direct diagnostics and pipelines.
- [x] **M53 — Wall clock and deadlines.** [UTC clocks and deadlines](../userspace/processes.md#wall-clock-and-deadlines) cover the RTC, firmware and elapsed-only boot paths. [`date`](../guides/monitoring.md#wall-clock), both BusyBox builds, the SDK and musl use the same time origin for real-time waits, timers, boot records and UDP timestamps.
- [x] **M54 — File timestamps.** [File times](../subsystems/filesystem.md#file-times) reach [Linux and SDK callers](../userspace/files.md#file-timestamps), [`stat`, `touch`, `date`, `ls` and `cp`](../guides/storage.md#file-timestamps). File copies preserve times on request and FAT32 journals date changes across reboots.
- [x] **M55 — IPv4 loopback.** [Local routing](../subsystems/networking.md#ipv4-loopback) handles ICMP, UDP and TCP on loopback aliases and the assigned address. Both user ABIs support [local connections](../userspace/sockets.md#local-ipv4-addresses) with or without Ethernet. [`netinfo` and `netstat`](../guides/networking.md#ipv4-loopback) distinguish local counters and endpoints.
- [x] **M56 — UDP broadcast and multicast.** [Shared bindings and group filters](../userspace/sockets.md#broadcast-and-multicast) support directed and limited broadcasts, per-interface group joins, local copies, independent queues and [IGMPv2](../subsystems/networking.md#ipv4-group-delivery). [`udp` and `netstat -g`](../guides/networking.md#broadcast-and-multicast) send, receive and inspect group traffic.
- [x] **M57 — IPv6 addressing and UDP.** [IPv6 discovery and routing](../subsystems/networking.md#ipv6-discovery-and-routing) support local echo, duplicate detection, SLAAC, neighbor discovery and MLDv1. [IPv6-only datagrams](../userspace/sockets.md#ipv6-datagram-sockets) support scoped names, controls, batches, concurrency and [network commands](../guides/networking.md#ipv6-addresses-and-datagrams).
- [x] **M58 — IPv6 streams and clients.** [TCP](../userspace/sockets.md#ipv6-stream-sockets) supports active and passive IPv6 connections, native handles and stream metrics. [DNS and clients](../guides/networking.md#ipv6-streams-and-dns) support A and AAAA on either transport, bracketed HTTP addresses and dual-family TCP and UDP services.
- [x] **M59 — Multiple Ethernet links.** [Up to four adapters](../guides/networking.md#multiple-network-interfaces) support independent leases, IPv6 configuration and traffic on MMIO and PCI. [Interface queries](../userspace/sockets.md#network-interfaces), per-socket device binding, scoped commands, BusyBox records and [shared interrupt handling](../subsystems/networking.md#multiple-ethernet-links) work together.
- [x] **M60 — Linux route netlink.** [Read-only Linux routing sockets](../userspace/sockets.md#linux-route-netlink) support link, address, route and neighbor queries, libc interface discovery, BusyBox `ip` and [native route diagnostics](../guides/networking.md#route-queries). Shared descriptors, overlapping requests, partial batches and concurrent readers use [bounded reply queues](../subsystems/networking.md#routing-socket-snapshots).

### PCI resources and interrupts

- [x] **M61 — PCI memory resources.** The [resource planner](../subsystems/drivers.md#enumeration-and-resource-ownership) reserves firmware assignments, places missing 32-bit and 64-bit BARs and updates bridge windows with readback and rollback. `lspci -v` shows [ownership and sizes](../guides/hardware.md#pcie-devices).
- [x] **M62 — PCI bus numbering.** The [enumerator](../subsystems/drivers.md#enumeration-and-resource-ownership) assigns missing bridge numbers without changing configured siblings. It validates every register change and rolls back failed subtrees. `lspci -v` shows the inclusive range and owner.
- [x] **M63 — Interrupt controllers.** [Device tree discovery](../subsystems/drivers.md#interrupt-routing) selects PLIC, direct APLIC or APLIC-IMSIC on four harts. [`irqstat`](../guides/hardware.md#interrupts), the native API and `/proc/interrupts` show source claims and shared owners.
- [x] **M64 — PCI MSI-X.** [Queue binding](../subsystems/drivers.md#pci-message-interrupts) routes Ethernet and entropy messages to the supervisor IMSIC. [`lspci -v` and `irqstat`](../guides/hardware.md#pci-interrupt-modes) show the active source and whether INTx is in use.

### File transfers and locking

- [x] **M65 — File and pipe transfers.** [Linux transfer calls](../userspace/files.md#file-and-pipe-transfers) share offset and short-write handling. [File commands](../guides/io.md#file-and-pipe-transfers) use these calls across regular files, streams and pipelines of up to eight stages.
- [x] **M66 — Advisory locks.** [Process, OFD and whole-file locking](../userspace/files.md#advisory-locks) cover blocking requests and descriptor lifetime. [Lock commands](../guides/io.md#advisory-locks) run programs with exclusive or shared access and show pending conflicts.

### File notifications and system logging

- [x] **M67 — File notifications.** [Linux file watches](../userspace/files.md#file-notifications) report file and directory activity, paired renames, queue overflow and descriptor state. [inotify and tail](../guides/io.md#file-notifications-and-log-following) watch directories and follow open files or replacement paths.
- [x] **M68 — System logs.** [System log interfaces](../userspace/files.md#system-logs) expose boot diagnostics, private device readers and a shared classic cursor. [dmesg, logger and syslogd](../guides/io.md#system-logs) filter, follow, forward and rotate application records.

### Architecture ports

- [x] **M69 — AArch64.** [Boot and exception handling](../architecture/boot-and-hal.md) support four CPUs, user isolation and both ABIs. [Verification](verification/m69.md) covers MMIO, PCI, GICv3 with ITS and the RISC-V baseline.
- [x] **M70 — x86-64.** [Q35 discovery](../subsystems/drivers.md#interrupt-routing) provides PCI, serial and interrupt routing. [Verification](verification/m70.md) covers both ABIs, three-target boot and device tests, shared data and foreign ELF rejection.
- [x] **M71 — Platform compatibility.** [Profile tests](../development/testing.md#comparing-installations) select a QEMU and EDK2 installation together. [Verification](verification/m71.md) covers two versions, file exchange, interrupts and split OVMF banks.

### Service management, Linux programs and storage

- [x] **M72 — Service supervision.** [PID 1 and svc](../guides/services.md) start, stop and restart foreground groups from a persistent configuration. [Verification](verification/m72.md) covers normal boots, invalid updates and failure recovery.
- [x] **M73 — GNU runtime.** [GNU programs](../guides/linux.md#gnu-programs) run with a pinned glibc loader, NPTL, `clone3` and atomic futex wake operations. [Verification](verification/m73.md) covers all three target ABIs and Linux error handling.
- [x] **M74 — Writable ext2.** [Storage](../guides/storage.md#using-ext2) supports Unix mode checks, persistent links and directory moves. [Verification](verification/m74.md) covers cross-boot access and independent volume checks.
- [x] **M75 — Ext volumes.** [lwext4](../subsystems/filesystem.md#ext2) handles three disk formats and protected write recovery. [Verification](verification/m75.md) covers injected faults, foreign images and full and lean builds.
- [x] **M76 — FAT volumes.** [FatFs](../guides/storage.md#choosing-a-fat-disk) formats the EFI partition and serves FAT12, FAT16, FAT32 and exFAT on data disks. [Verification](verification/m76.md) covers log replay, Linux interoperability and both source packages.
- [x] **M77 — Service dependencies.** [Startup settings](../guides/services.md) control readiness, dependencies and automatic startup. [Verification](verification/m77.md) covers recovery, timeout, invalid edits and session checks.
- [x] **M78 — Vector futex waits.** [Linux processes and threads](../userspace/processes.md#threads-and-futexes) support independent child TLS and waiting on multiple addresses. [Verification](verification/m78.md) covers requeue, shared pages, signals and timeouts.
- [x] **M79 — QEMU and firmware comparisons.** [Archived evidence](verification/m79.md) covers two releases on three architectures, swapped firmware, service recovery and unchanged exchange disks.
- [x] **M80 — Import media.** [ISO 9660 and NTFS](../guides/storage.md#importing-read-only-media) work alongside a writable volume. [Verification](verification/m80.md) covers both profiles, independent images, copies and source hashes.
- [x] **M81 — Temporary storage.** [Volatile ext2](../subsystems/filesystem.md#temporary-volumes) shares the upstream driver with persistent disks. [Verification](verification/m81.md) covers allocation failures, open sparse files, sockets and reboot behavior.
- [x] **M82 — Cater engineering layout.** [Components](../architecture/overview.md) have explicit import boundaries. [Verification](verification/m82.md) covers normal and validation images, data compatibility and source rebuilds on both profiles.
