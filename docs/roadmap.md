# Cater Kernel roadmap

Cater runs on RISC-V 64 under QEMU `virt`. The latest completed milestone is **M39**. The Linux userspace series passed local and hosted acceptance. Each verified merge is published to `main`. Hosted CI runs at module acceptance. See [how to run Cater](../README.md#quick-start) or jump to [current capabilities](#current-capabilities), [open work](#open-work) or [verification](#verification).

| Status | Meaning | Current scope |
| --- | --- | --- |
| Complete | The milestone passed the required local checks. | M1–M39 |
| Implemented, awaiting verification | Code exists and a named acceptance check remains open. | None |
| In progress | Part of a larger feature works. The remaining scope is listed below. | Networking, signal descriptors and PCI |
| Planned | Work has yet to start. Unnumbered items have no committed order. | [Backlog](#open-work) |

## Milestone map

```mermaid
flowchart LR
    core["✓ M1–M6<br/>Kernel core"] --> user["✓ M7–M12<br/>Userspace and VFS"]
    user --> disk["✓ M13–M14<br/>Persistent storage"]
    disk --> eth["✓ M15<br/>Ethernet and IPv4"]
    eth --> pci["✓ M16<br/>PCIe"]
    pci --> udp["✓ M17<br/>UDP, DHCP and DNS"]
    udp --> tcp["✓ M18<br/>TCP client"]
    tcp --> sockets["✓ M19<br/>Socket descriptors"]
    sockets --> datagrams["✓ M20<br/>UDP sockets"]
    datagrams --> concurrent["✓ M21<br/>Concurrent TCP clients"]
    concurrent --> listeners["✓ M22<br/>TCP servers"]
    listeners --> readiness["✓ M23<br/>Nonblocking I/O"]
    readiness --> peers["✓ M24<br/>UDP services and DNS"]
    peers --> transport["✓ M25<br/>TCP reliability and throughput"]
    transport --> events["✓ M26<br/>Event-driven I/O and TCP messages"]
    events --> files["✓ M27<br/>Persistent file operations"]
    files --> paths["✓ M28<br/>Directory descriptors and file tools"]
    paths --> paging["✓ M29<br/>Mapped file resizing and demand paging"]
    paging --> offline["✓ M30<br/>Offline FAT32 integrity checks"]
    offline --> linux["✓ M31<br/>Static musl and BusyBox programs"]
    linux --> signals["✓ M32<br/>Linux signals and BusyBox shell"]
    signals --> entropy["✓ M33<br/>VirtIO entropy and Linux startup"]
    entropy --> linking["✓ M34<br/>Dynamic Linux programs"]
    linking --> threads["✓ M35<br/>Linux threads and futexes"]
    threads --> control["✓ M36<br/>IPv4 control messages"]
    control --> local["✓ M37<br/>Local socket pairs"]
    local --> named["✓ M38<br/>Named local sockets"]
    named --> eventfds["✓ M39<br/>Linux event descriptors"]
    eventfds -.-> signal_io["In progress M40<br/>Signal descriptors and timed commands"]
    classDef complete fill:#e2f6eb,stroke:#218559,color:#103d2a
    classDef planned fill:#f1f5f9,stroke:#64748b,color:#1e293b,stroke-dasharray:5 4
    class core,user,disk,eth,pci,udp,tcp,sockets,datagrams,concurrent,listeners,readiness,peers,transport,events,files,paths,paging,offline,linux,signals,entropy,linking,threads,control,local,named,eventfds complete
    class signal_io planned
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
- [x] **M12 — Engineering documentation.** [Process and syscall contracts](userspace-and-syscalls.md) and [VFS and driver design](vfs-and-drivers.md).

### Storage, buses and networking

- [x] **M13 — Persistent storage.** VirtIO block devices, writable FAT32 at `/data`, redirection, append and removal across reboots.
- [x] **M14 — Directories and long names.** Growing directories, nested paths, quoted UTF-8 names, `mkdir` and `rmdir`.
- [x] **M15 — Ethernet and IPv4.** VirtIO-MMIO v1/v2, ARP, ICMP echo, `netinfo` and `ping`.
- [x] **M16 — PCIe and VirtIO-PCI.** Firmware-configured ECAM buses, bridge traversal, INTx routing, PCI storage and networking, and `lspci`.
- [x] **M17 — UDP, DHCP and DNS.** A bounded UDP request and reply API, dynamic IPv4 leases, renewal, rebinding, DNS A records, `nslookup` and hostname support in `ping`.
- [x] **M18 — TCP client.** Active IPv4 connections, ordered stream reads and writes, bounded retransmission, timeouts, half-close, [native stream handles](userspace-and-syscalls.md#tcp-stream-handles) and the `httpget` command.
- [x] **M19 — Socket descriptors.** [IPv4 stream sockets](userspace-and-syscalls.md#ipv4-stream-sockets) support `socket`, `connect`, `read`, `write`, `writev`, `shutdown` and `close`. Duplicated and inherited descriptors share the stream. `httpget` now uses this API.
- [x] **M20 — UDP sockets.** [IPv4 datagram sockets](userspace-and-syscalls.md#ipv4-datagram-sockets) support `bind`, `getsockname`, `sendto`, `recvfrom` and `read`. Each bound port has its own queue. The DNS resolver uses these sockets and checks the reply source.
- [x] **M21 — Concurrent TCP clients.** Up to 16 native and POSIX clients share the interface with independent buffers, timers and cleanup. [Socket queries and receive timeouts](userspace-and-syscalls.md#socket-addresses-and-options) and [`netstat`](userspace-and-syscalls.md#network-diagnostics) expose live state. DHCP startup now arms interrupts before sending and checks for missed receive notifications until a lease arrives.
- [x] **M22 — TCP servers.** [TCP listeners](userspace-and-syscalls.md#tcp-listeners) support `bind`, `listen`, `accept` and `accept4`. The SDK, `SO_ACCEPTCONN` and `netstat` expose the new operations and queue state. [`echod`](../README.md#tcp-echo-server) serves concurrent host clients through optional QEMU port forwarding.
- [x] **M23 — Nonblocking I/O.** [`fcntl` and `ppoll`](userspace-and-syscalls.md#descriptor-flags-and-readiness) cover descriptor flags and readiness. TCP and UDP support `SOCK_NONBLOCK`, including asynchronous TCP opens with `SO_ERROR`. [`echod`](vfs-and-drivers.md#tcp-servers) serves multiple clients from one event loop and retains its optional `--fork` mode.
- [x] **M24 — UDP services and DNS.** [Connected UDP](userspace-and-syscalls.md#connected-udp) supports peer selection, source filtering, disconnect, shutdown, error reporting and shared state across aliases. [Vector and batch I/O](userspace-and-syscalls.md#vectors-and-batches) preserves packet boundaries. The [UDP client and server](../README.md#udp-client-and-server) use the SDK. `netstat` shows peers and drops. The resolver retries matching truncated DNS responses over TCP.
- [x] **M25 — TCP reliability and throughput.** The [TCP transport](vfs-and-drivers.md#tcp-client) pipelines segments, buffers out-of-order data and FIN, adapts the retransmission timer and recovers from loss with congestion and flow control. [`netstat -t`](userspace-and-syscalls.md#network-diagnostics) shows per-connection counters. [`tcp` and the host echo peer](../README.md#tcp-transfers) support binary files, pipes and verified concurrent transfers. Forked servers also exercise [SMP stack reuse](concurrency-and-smp.md#3-preemptive-kernel-thread-scheduler-srckesched).
- [x] **M26 — Event-driven I/O and TCP messages.** [I/O waits](concurrency-and-smp.md#io-waits-and-deadlines) cover sockets, pipes and UART input, including descriptor replacement, final close, shutdown and deadlines. The SDK supports [stream messages](userspace-and-syscalls.md#stream-messages) and per-thread wait counters. [`muxd`](../README.md#mixed-tcp-and-udp-server) serves TCP and UDP with pipe or console control.
- [x] **M27 — Persistent file operations.** [FAT32 recovery](vfs-and-drivers.md#write-ordering-and-failures) covers moves, replacements, directory growth, file data and allocation updates. [File mappings and writeback](userspace-and-syscalls.md#file-mappings-and-writeback) support shared pages across opens and fork, private snapshots, page offsets, partial unmap, `fsync`, `fdatasync` and `msync`. [`mv`, `sync` and `mmap`](../README.md#moving-and-editing-files) expose the operations in Cater.
- [x] **M28 — Directory descriptors and file tools.** [Directory-relative calls](userspace-and-syscalls.md#directory-descriptors) resolve paths from open directories or the working directory. Both survive moves, including a parent moved by a forked child. `/tmp` now supports rename. [`cp`, `cmp` and `find`](../README.md#copying-and-comparing-trees) cover cross-mount copying, binary comparison and recursive traversal.
- [x] **M29 — Mapped file resizing and demand paging.** [Shared FAT32 pages](memory-management.md#shared-file-pages) load on access and remain coherent across descriptors, mappings and fork. [Resizing](userspace-and-syscalls.md#changing-the-file-size) invalidates affected translations across CPUs. `truncate`, `ftruncate` and `mincore` are available in the SDK. The [shell tools](../README.md#resizing-and-probing-files) resize files and measure first access.
- [x] **M30 — Offline FAT32 integrity checks.** The [host checker](../README.md#checking-a-data-disk) validates boot records, both FATs, VFAT names, directory links, cluster ownership and exact file lengths. It [projects journal recovery](vfs-and-drivers.md#offline-integrity-checks) without modifying the disk. Text and JSON reports distinguish clean, pending and corrupt volumes.

### Linux userspace

- [x] **M31 — Static musl and BusyBox programs.** The [Linux startup and syscall tests](userspace-and-syscalls.md#static-linux-programs) run a statically linked C program and a pinned BusyBox 1.37.0 static PIE alongside the Cater tools. They cover TLS and floating-point isolation, argument limits, invalid images, signal masks, identity, terminal detection, creation masks, shared file positions, pipes and persistent copies.

- [x] **M32 — Linux signals and the BusyBox shell.** [Signal delivery](userspace-and-syscalls.md#signal-delivery) covers handlers, alternate stacks, masks, queued values, interrupted I/O, safe return, stop and continue, child status and automatic reaping. The [BusyBox shell example](../README.md#static-linux-programs) uses a signal trap and external programs in a pipeline.

- [x] **M33 — VirtIO entropy and Linux startup.** The [VirtIO driver](vfs-and-drivers.md#8-virtio-entropy) supports MMIO v1, MMIO v2 and PCI. [Linux entropy calls](userspace-and-syscalls.md#entropy-and-startup-data) include `getrandom`, read-only random devices, nonblocking reads, readiness and a fresh `AT_RANDOM` block on exec.

- [x] **M34 — Dynamic Linux programs.** The [ELF loader and Linux ABI](userspace-and-syscalls.md#dynamic-linux-programs) launch the musl interpreter, a PIE with a startup dependency and a runtime plugin, and Alpine's dynamic BusyBox. The SDK adds positional reads and private page protection. The QEMU runner checks every suite marker in order.

- [x] **M35 — Linux threads and futexes.** Shared [process resources and per-thread signals](userspace-and-syscalls.md#threads-and-futexes), SMP-safe [task reaping](concurrency-and-smp.md#thread-lifetime), private and shared futexes, robust owner cleanup, [SDK joins and the threads command](../README.md#threads). Both musl probes run pthreads on four CPUs.

### Socket messages and local IPC

- [x] **M36 — IPv4 control messages.** [Per-send overrides and receive metadata](userspace-and-syscalls.md#udp-control-messages) work with UDP messages and batches. The [SDK and CLI](../README.md#udp-client-and-server) expose the original destination, interface, TTL, type of service, arrival time and receive queue overflows.
- [x] **M37 — Local socket pairs.** [Streams, datagrams and sequenced packets](userspace-and-syscalls.md#local-socket-pairs) carry bytes, file references and sender credentials. The [SDK and fdcat](../README.md#local-sockets) exercise transfers across fork. Group reservations protect descriptor publication across failed copies.
- [x] **M38 — Named local sockets.** [Abstract names and ramfs paths](userspace-and-syscalls.md#named-local-sockets) support queued streams, sequenced packets, addressed datagrams and passing open files across exec. [Socket inventory](userspace-and-syscalls.md#network-diagnostics) and [fdcat](../README.md#local-sockets) expose the new operations.

### Linux event-driven I/O

- [x] **M39 — Linux event descriptors.** [Counters, timers and epoll](userspace-and-syscalls.md#event-descriptors) support nonblocking, edge-triggered, one-shot and timed operations with descriptor transfer. The [SDK](../user/lib/events.zig) drives both echo servers and the [events diagnostic](../README.md#event-descriptors).

## Current capabilities

| Area | Try it now | Current boundary |
| --- | --- | --- |
| [Networking](vfs-and-drivers.md#6-networking) | Run `netinfo`, `ping`, `nslookup example.com` or `ping example.com`. | One NIC, one shared native ICMP/UDP request slot and 16 TCP slots shared by inbound and outbound connections. UDP payloads fit a single frame. DNS returns the first matching IPv4 answer and accepts TCP replies up to 4096 bytes. |
| [TCP client](vfs-and-drivers.md#tcp-client) | [Start a local server](../README.md#networking), then run `httpget http://10.0.2.2:8080/roadmap.md`. | Each connection has 16 KiB of send space and a 12 KiB receive window. `httpget` supports plain HTTP/1.0. |
| [TCP transfers](../README.md#tcp-transfers) | Run `zig build tcp-echo` on the host and `tcp --bench 10.0.2.2 53538 262147 4` in Cater. | Up to 16 streams, subject to available slots. Cumulative ACKs, no SACK, window scaling or timestamps. |
| [TCP server](vfs-and-drivers.md#tcp-servers) | [Forward a host port](../README.md#tcp-echo-server), then run `echod 2222 1` in Cater. | Eight TCP bindings. Each listener queues 1–16 pending connections, including incomplete handshakes. `echod` serves eight clients at a time. |
| [Socket descriptors](userspace-and-syscalls.md#ipv4-stream-sockets) | Use `SOCK_STREAM` with `AF_INET`. Run `zig build test-qemu` to exercise `dup`, `fork`, `execve`, `CLOEXEC` and half-close. | Blocking and nonblocking IPv4 clients and servers. Handshakes, queued connections and closing streams count toward the 16 slots. |
| [Descriptor readiness](userspace-and-syscalls.md#descriptor-flags-and-readiness) | Use `poll` or `ppoll` on sockets, pipes, files and the console. Run `muxd` to mix TCP, UDP and stdin. | Up to 64 entries. Matching events and the original deadline trigger a rescan. Timeout precision depends on the scheduler tick. `ppoll` accepts a temporary signal mask. |
| [Event descriptors](userspace-and-syscalls.md#event-descriptors) | Run `events 10 5`, `musl-test --epoll` and `dynamic-test --epoll-wait`. | Counters and timers use eight-byte records. Each epoll set allows 64 interests and two levels of nesting. Timeouts use the 100 Hz scheduler and all clocks advance with uptime. |
| [Stream messages](userspace-and-syscalls.md#stream-messages) | Use `send`, `recv`, `sendmsg`, `recvmsg`, `sendmmsg` and `recvmmsg`. | Up to 64 messages and 64 vectors per message. TCP sends accept at most 4096 bytes per entry. Retry a short suffix before later entries. No ancillary data. |
| [Network diagnostics](userspace-and-syscalls.md#network-diagnostics) | Run `netstat` for endpoints, TCP state and queue sizes. Use `netstat -t` for flow timing, windows and loss, and `netinfo` for DHCP and device counters. | Each call snapshots the primary interface across processes. Per-flow TCP statistics end at teardown. |
| [UDP sockets](vfs-and-drivers.md#udp-sockets) | Try [`udp --info` and `udpechod`](../README.md#udp-client-and-server) or use `SOCK_DGRAM` with `AF_INET`. | IPv4 unicast, 16 ports, four queued packets per port and 1472 bytes per datagram. Up to 64 messages per batch, 64 vectors and 256 outgoing [control bytes](userspace-and-syscalls.md#udp-control-messages) per message. |
| [Storage](vfs-and-drivers.md#verification) | Run `mkdir /data/demo`, `echo hello > /data/demo/greeting` and `cat /data/demo/greeting` after reboot. | FAT32 moves stay on `/data`. Open targets are busy. Recovery assumes atomic sector writes and flushes. Larger writes can leave a committed prefix. |
| [Offline inspection](vfs-and-drivers.md#offline-integrity-checks) | Stop QEMU and run `zig build fatcheck -- --json cater-data.img`. | Read-only diagnostics for unpartitioned Cater data images. The first structural error stops the scan. No in-place repair or validation of arbitrary payload contents. |
| [Directory descriptors](userspace-and-syscalls.md#directory-descriptors) | Move an ancestor of the working directory and run `pwd`. Use `fchdir` or pass directory descriptors to the SDK's `*at` functions. | 255 bytes per input path and 4095 bytes for the displayed working directory, excluding NUL. Directory reads share a cursor across duplicates. |
| [File tools](../README.md#copying-and-comparing-trees) | Try `cp -r /etc /tmp`, `find /tmp/etc -name motd` and `cmp /etc/motd /tmp/etc/motd`. | Traversal supports 24 directory levels. `find` matches exact names. `cp` publishes one regular file at a time. A failed tree copy can leave completed entries. |
| [Mapped files](userspace-and-syscalls.md#file-mappings-and-writeback) | Run `truncate -s 12345 /data/probe` and `mmap --probe /data/probe 9000`. A new view goes from 0 to 1 resident page. | Shared views on FAT32 only, 64 cache pages per file, eager private snapshots. A whole page past EOF faults with `SIGBUS`. |
| [PCIe](vfs-and-drivers.md#7-pcie-and-virtio-pci) | Start with `zig build run -Dvirtio-pci=true` and run `lspci`. | The firmware assigns BARs and configures bridges. Device interrupts use INTx. |
| [Userspace](userspace-and-syscalls.md) | Run `ls /bin`, `sysinfo` or `echo hello \| cat`. | The SDK covers a subset of Linux calls and a separate native ABI. |
| [Local sockets](userspace-and-syscalls.md#named-local-sockets) | Try `fdcat --send @demo /etc/motd \| fdcat --listen @demo`, `netstat -x` and `dynamic-test --unix-life`. | Pairs, abstract names and ramfs paths under `/tmp`. Up to 64 pending connections. Eight 4096-byte segments per direction. Up to 64 descriptors per message. Cyclic references are rejected. |
| [Threads](../README.md#threads) | Run `threads 8`, `musl-test --threads` and `dynamic-test --futex`. | 64 live members per group. Tasks stay on their assigned CPU. No priority-inheritance futexes. |
| [Static Linux programs](../README.md#static-linux-programs) | Run `musl-test`, then `busybox echo hello Cater \| busybox cat`. | RISC-V 64 static ELF with shared-resource threads. Verified BusyBox applets include `sh -c`, `echo`, `cat`, `ls` and `cp`. Signals target individual positive IDs. Interactive job control remains open. |
| [Dynamic Linux programs](../README.md#dynamic-linux-programs) | Run `dynamic-test`, list dependencies with `/lib/ld-musl-riscv64.so.1 --list /bin/dynamic-test` and try `/usr/bin/busybox sh -c 'echo hello'`. | RISC-V 64 musl, fixed load biases, private mappings with W^X. Shared mapping protection changes remain unsupported. |
| [Entropy](userspace-and-syscalls.md#entropy-and-startup-data) | Run `musl-test --entropy` or [read 16 bytes through BusyBox](../README.md#entropy). | One host-supplied source, no software pool. A missing device leaves both device files and the startup block absent. |

## Open work

The next milestone completes the planned Linux event-driven I/O module.

- [ ] **M40 — Signal descriptors and timed commands (in progress).** `pselect6` and the shared poll path passed 123 host tests and two MMIO boots with 63 user suites. Static and dynamic musl passed interactive PCI checks for descriptor sets, timer waits, errors and mask restoration. `signalfd4`, thread-directed queued signals and epoll registration passed 127 host tests and two PCI boots with 67 user suites. Verify the `timeout` command, child reaping and timer behavior across both musl builds. Run combined local and hosted acceptance for M39–M40.
- [ ] **Network expansion.** Add IPv6, multicast, broadcast and support for multiple interfaces.
- [ ] **Userspace compatibility.** Track the remaining [Linux ABI gaps](userspace-and-syscalls.md#system-calls-used-by-the-fixtures). Priority-inheritance futexes, CPU affinity changes, interactive job control and additional C runtimes remain open.
- [ ] **PCIe.** Add resource assignment, MSI/MSI-X and hotplug.
- [ ] **Architecture ports.** Bring up x86_64 and AArch64 with the shared `BootInfo` contract. LoongArch64 is a longer-term HAL target.

## Verification

| Check | Evidence |
| --- | --- |
| Formatting and build | `zig build fmt-check` and `zig build` produce the `fatcheck` executable and a bootable image with 29 user programs, a musl interpreter and two shared libraries. |
| Host tests | `zig build test` covers the ABI, event counters, timer arithmetic, weak object promotion, ELF interpreter paths and dynamic tables, entropy ownership, signal masks, Linux payload validation, directory record validation, component walks, memory, file sizing, storage fault injection, recovery projections, malformed images, CLI error handling, packet handling, lease transitions, DNS parsing, TCP loss, congestion control, RTT estimation, reassembly, passive opens, listener backlog limits, deferred FIN, nonblocking ARP resolution, connection isolation, socket timeouts, notification filtering, poll masks and deadlines, IPv4 socket layout, UDP peer filtering, queue limits, ICMP error matching, message layouts, unaligned control records, IPv4 overrides through ARP, overflow counters, local credentials and rights bounds, counted addresses, socket indexes, escaped names, ordered boot reports and HTTP request parsing. |
| QEMU | `zig build test-qemu` runs eight kernel and 62 user suites on each of two four-hart boots. Both boots verify event counters, deadline propagation, descriptor reuse, one-shot delivery, mixed epoll servers, local descriptor transfer, credentials, interruption, accept and receive rollback, address reuse, backpressure, `fdcat`, `netstat -x`, atomic unlink, thread groups, futex queues, SDK joins, static and dynamic musl startup, guarded private mappings, entropy availability and signal delivery, BusyBox file operations, shell traps and exit status. Offline checks surround the staged transaction. The second boot recovers it, reads the first boot's files and uses a different DHCP subnet. Both verify UDP metadata, retries, truncated control buffers, queue overflow, DNS over UDP and TCP and exchange TCP streams and UDP datagrams with loopback clients and servers. |
| PCI and optimization | Repeat with `-Dvirtio-pci=true`, `-Doptimize=safe` and both together to cover direct and bridged PCI NICs and optimized kernel stacks. |

The [Actions history](https://github.com/0x1ce3/cater/actions/workflows/ci.yml) records remote results per commit. The [Ubuntu runner repair](https://github.com/0x1ce3/cater/actions/runs/50580752408) verified the explicit RISC-V emulator and Bochs ROM dependencies on the M16 baseline. [M17 CI](https://github.com/0x1ce3/cater/actions/runs/50582012325) passed the Windows and Linux host tests and the QEMU job.

**M18 local verification.** All 39 host tests passed. All four QEMU configurations passed both boots. Each guest sent 3001 bytes and verified 6002 response bytes, both FIN orders and last-handle cleanup. A separate bridged PCI shell run fetched an 8752-byte HTTP body, checked the redirected file on a temporary disk and reconnected after a timeout. A packet capture verified two SYN retransmissions with the same sequence number. [M18 CI](https://github.com/0x1ce3/cater/actions/runs/50583466947) passed both host jobs and the QEMU job.

**M19 local verification.** Formatting, image construction and all 41 host tests passed. All eight QEMU boots passed. The [loopback fixture](vfs-and-drivers.md#network-tests) checked byte ordering across `fork`, `execve` and short writes. The guest verified both shutdown directions, descriptor exhaustion and reuse, invalid arguments, and retry after a cross-page copy fault. A bridged PCI shell run fetched and read back an 8752-byte HTTP body on a temporary disk and reconnected after a timeout. [M19 CI](https://github.com/0x1ce3/cater/actions/runs/50584734647) passed the Windows and Linux host checks and the QEMU job.

**M20 local verification.** Formatting, image construction and all 45 host tests passed. All four QEMU configurations passed both boots. The [UDP tests](vfs-and-drivers.md#network-tests) checked source addresses, packet boundaries, zero and maximum lengths, truncation, failed copies, port reuse, table exhaustion and coexistence with native queries. In a separate bridged PCI shell run on an isolated subnet, `nslookup` ignored replies from the wrong port and resolved two more queries after a timeout. [M20 CI](https://github.com/0x1ce3/cater/actions/runs/50585878391) passed the Windows and Linux host checks and the QEMU job.

**M21 local verification.** Formatting, image construction and all 49 host tests passed. All four QEMU configurations passed both boots with 8 kernel and 15 user suites each. The [parallel TCP tests](vfs-and-drivers.md#network-tests) checked a stalled receiver, independent timeouts, 16 clients to one server, rejection of a seventeenth connection and recovery after close. In a separate bridged PCI shell run, a local HTTP server waited for two `httpget` processes to connect before answering either request. A subsequent fetch succeeded and `netstat` confirmed cleanup. [M21 CI](https://github.com/0x1ce3/cater/actions/runs/50587567804) passed both host checks and the QEMU job.

**M22 local verification.** Formatting, image construction and all 53 host tests passed. All four QEMU configurations passed both boots with 8 kernel and 17 user suites each. The [server tests](vfs-and-drivers.md#network-tests) exercised backlog limits, accept timeouts, descriptor exhaustion, port reuse and two concurrent clients, including a 6145-byte binary echo. In a separate PCI shell run, three clients used `echod 2222 3`. One held its connection open while the others completed, including a 16640-byte binary transfer. `netstat` showed no remaining sockets after the server exited. The [README example](../README.md#tcp-echo-server) also returned `b'Cater'` on an MMIO boot. [M22 CI](https://github.com/0x1ce3/cater/actions/runs/50589032841) passed both host checks and the QEMU job.

**M23 local verification.** Formatting, image construction and all 57 host tests passed. All four QEMU configurations passed both boots with 8 kernel and 20 user suites each. The [readiness tests](vfs-and-drivers.md#network-tests) checked 64 mixed entries, alias and fork behavior, pipe hangups, timeouts, cancelled opens, failed `SO_ERROR` copies, UDP peek, short writes and both echo modes. In a separate PCI shell run, `echod 2222 9` held eight clients open, queued the ninth and echoed all 16640 bytes to it after one slot was freed. `netstat` then confirmed cleanup. [M23 CI](https://github.com/0x1ce3/cater/actions/runs/50590641417) passed the Windows and Linux host checks and the QEMU job.

**M24 local verification.** Formatting, image construction and all 61 host tests passed. All four QEMU configurations passed both boots with 8 kernel and 25 user suites each. The [UDP and DNS tests](vfs-and-drivers.md#network-tests) covered filtering, peer changes across `fork`, disconnect, shutdown, scatter and gather, partial batches, failed copies, two host clients and a truncated DNS reply retried over TCP. A separate PCI shell run echoed four packets including a 1472-byte payload, checked the client's 100 ms timeout and verified cleanup. Both [README examples](../README.md#udp-client-and-server) returned `Cater` on an MMIO boot with TCP and UDP forwarding enabled. The persistent data disk checksum was unchanged. [M24 CI](https://github.com/0x1ce3/cater/actions/runs/50592498618) passed both host checks and the QEMU job.

**M25 local verification.** Formatting, image construction and all 68 host tests passed. The [transport tests](vfs-and-drivers.md#network-tests) include dropped bursts, reordered segments, partial ACKs, wraparound, zero windows and FIN behind a gap. Each of eight QEMU boots passed 8 kernel and 26 user suites. Four concurrent connections each sent and verified 65539 bytes. Every boot measured a 4096-byte peak flight on at least one stream and zero retransmissions during this benchmark. The rates below aggregate the four streams in each direction and include guest byte verification. They are local observations without a speed threshold.

| QEMU configuration | First boot (KiB/s each way) | Second boot (KiB/s each way) |
| --- | ---: | ---: |
| MMIO debug | 1957 | 1896 |
| PCI debug | 1994 | 1878 |
| MMIO safe | 4178 | 4060 |
| PCI safe | 4485 | 4782 |

A separate PCI shell run verified the [pipe and file examples](../README.md#tcp-transfers), four streams totaling 1048588 bytes each way, rejection of 17 streams and detection of a byte mismatch at offset 23. Thirty-two inbound connections in groups of four each exchanged 262147 bytes with `echod --fork`. `netstat` confirmed cleanup. The persistent data disk checksum was unchanged. [M25 CI](https://github.com/0x1ce3/cater/actions/runs/50594524626) passed the Windows and Linux host checks and the QEMU job.

**M26 local verification.** Formatting, the 17-program image, all 70 host tests and a Linux cross-compile check of the QEMU runner passed. The four QEMU configurations each completed both boots with 8 kernel and 29 user suites. All eight [idle measurements](vfs-and-drivers.md#network-tests) over 64 entries and 120 ms recorded two scans, one sleep, one timeout and zero notification wakeups, including traffic on an unrelated pipe. These are per-thread I/O counts. Protocol timers and the scheduler tick remain active.

On every boot the host delayed reads on a 131075-byte stream until another TCP stream and three datagrams from two UDP peers completed. Both echoes matched, and pipe input stopped `muxd`. A separate interactive PCI run rejected port zero, echoed TCP and binary UDP, woke the server from the UART, continued an existing connection after `q` and confirmed no remaining sockets in `netstat`. The persistent data disk checksum was unchanged. [M26 CI](https://github.com/0x1ce3/cater/actions/runs/50596561028) passed both host checks and the QEMU job.

**M27 local verification.** Formatting, the image with 18 user programs, all 76 host tests and the Linux runner cross-compile check passed. The [failure matrix](vfs-and-drivers.md#verification) interrupts six FAT32 operations at each sector write and flush, retries interrupted recovery and checks damaged replay inputs. The four QEMU configurations each passed two boots with 8 kernel and 31 user suites. Every second boot replayed the committed FAT and root-directory update. The host verified a clean journal and matching FAT heads. Both boots checked moved files and the 8197-byte mapped file, including its zero-filled gaps and final partial page.

A separate MMIO shell session exercised quoted names, `mv -n`, replacement, a mapped edit, rejected out-of-range edits, `sync` and `EXDEV`. A PCI boot of that same temporary image verified the edited bytes using both `mmap` and `cat` and removed the tree. The interactive data disk checksum stayed unchanged.

**M28 local verification.** Formatting, the 21-program image, 78 host tests and the Linux runner cross-compile check passed. Both debug and release-safe builds completed two four-hart boots on MMIO and two on PCI. Each boot passed 8 kernel and 33 user suites. [Suites 32 and 33](vfs-and-drivers.md#verification) cover moves from a forked process, descriptor exhaustion, retry after a failed directory read, deep paths, cross-mount tree copies, busy targets, binary comparison and cleanup after replay.

An interactive MMIO boot copied a quoted filename, rejected an existing destination and self-copy, and kept the shell in the same directory while its parent moved. A PCI boot reused the temporary disk, found and compared the copy, detected a byte-one mismatch and removed both trees. The interactive data disk checksum stayed unchanged.

**M29 local verification.** Formatting, the image with 22 user programs, all 79 host tests and the Linux runner cross-compile check passed. The [storage tests](vfs-and-drivers.md#verification) interrupt eight FAT32 operations at sector writes and flushes. All eight four-hart boots passed 8 kernel and 35 user suites across MMIO and PCI in debug and release-safe builds. Each boot exercised a 1 GiB virtual reservation on an empty file, a resize from a forked process, `SIGBUS` isolation and a 73-page working set with 64 pages resident. Each second boot verified the persisted markers after journal replay and removed the fixture.

An interactive MMIO boot probed a four-page file, wrote at offset 9000 and synced. A PCI boot of the same temporary disk read `0x43` there, rejected the out-of-range probe after shrink and read `0x00` after regrowth. The interactive disk checksum stayed unchanged.

**M30 local verification and filesystem acceptance.** Formatting, the kernel and user image, Linux cross-compile checks for `fatcheck` and the QEMU runner, all 84 host tests and the CLI error-exit check passed. The [failure matrix](vfs-and-drivers.md#verification) compares the projected decision and free count with a real mount after interrupted updates. It verifies byte equality and zero device writes. Separate CLI tests covered clean, rollback, replay, bad destinations, damaged redo data, FAT disagreement, partial and empty images, missing paths and usage errors. All inspected files retained their original SHA-256.

The four combinations of MMIO or PCI with debug or release-safe builds passed eight four-hart boots, each with 8 kernel and 35 user suites. All 12 offline checks passed. Each temporary disk went from `clean` to `replay` and back to `clean`, preserving the projected seven files and six directories before recovery. After cleanup only the 1031-byte fixture remained. The interactive disk was clean and unchanged. This completes the planned M27–M30 filesystem work. The combined push passed [all three CI jobs](https://github.com/0x1ce3/cater/actions/runs/50602997444).

M29 and M30 use `feat/mapped-files` and `feat/fat32-check` under the [branch naming rules](../AGENTS.md#4-git-development-workflow). Both merge messages now use the same names. All six affected published commits retain their original file trees, authors, timestamps and parent order.

**M31 local verification.** Formatting, the 24-program image, all 86 host tests and Linux cross-compilation of the QEMU runner and `fatcheck` passed. All four combinations of MMIO or PCI with debug or release-safe builds completed two four-hart boots each. Each boot passed 8 kernel and 37 user suites. The 12 offline checks saw eight files and six directories before and during replay and only the original 1031-byte file after cleanup. Suites 36 and 37 verified shared input across fork, failed copies, an 8211-byte BusyBox transfer and readback after recovery.

An early debug boot hit a kernel stack guard when a timer interrupted a FAT32 journal write. Synchronous POSIX I/O now borrows a process-owned scratch page. The fault did not recur in either full matrix after this change. A separate shell session ran the [examples](../README.md#static-linux-programs), saved a message on a temporary MMIO disk and read it back on PCI. The interactive disk retained its original SHA-256. On this Windows host the installed QEMU failed to initialize, so the tests ran with a workspace copy of the same executable and its matching libraries. The pinned BusyBox Git tree and extracted ELF both passed digest checks. Direct Zig access to GitHub failed locally. Git retrieved the dependency through the system proxy and Zig verified it from a local mirror.

**Post-M31 workspace cleanup.** Formatting and host checks passed before cleanup. Removing cached builds, old test images and logs reduced the workspace by 21.57 GiB. All five pinned packages and the working QEMU copy remain available. The persistent disk and Git backup retained their original SHA-256 digests. The next `zig build` will regenerate `zig-out`.

**M32 local verification.** Formatting, the 24-program image, 91 host tests and Linux cross-compilation checks for the QEMU runner, disk checker and cache cleaner passed. Each combination of MMIO or PCI with debug or release-safe binaries passed both four-hart boots, with 8 kernel and 39 user suites on each boot and 12 offline disk checks overall. The Windows host encountered a Zig standard library read error during parallel compilation. Rebuilding serially succeeded. Suites 38 and 39 exercise the BusyBox shell, floating-point and TLS restoration, coalescing, real-time ordering, `ppoll`, fork and exec, wait status, partial writes, restart and signal-frame rejection.

Separate PCI boots on a temporary disk ran `musl-test --signals` and the [README trap example](../README.md#static-linux-programs) through both QEMU stdio and a TCP serial connection. On Windows, sending a whole line in one write to redirected stdio dropped characters. Pacing the input and terminating it with LF produced the expected output on both transports.

The [build cleanup command](../tools/prune.zig) retained the two newest copies per output name. A preview and a real run agreed on 13 obsolete artifacts (742885376 bytes). A repeated preview found zero and the normal build succeeded again. The interactive disk retained its checksum. The [publication rules](../AGENTS.md#4-git-development-workflow) now reserve hosted CI for major module acceptance.

**M33 local verification.** Formatting, the 24-program image, 93 host tests and Linux cross-compilation of all three host tools passed. All four combinations of MMIO or PCI with debug or release-safe builds passed both boots. Two additional runs without entropy passed on MMIO debug and PCI release-safe. Each of 12 boots passed 8 kernel and 40 userspace suites. All 18 offline disk checks passed. The first release-safe compilation encountered a transient Windows read error on Zig's `fnv.zig`. An unchanged retry succeeded. Suite 40 checks flags, invalid destinations, short completions, descriptor aliases, four concurrent readers and fork and exec through musl. Separate PCI shell checks ran the [BusyBox sample](../README.md#entropy) and `musl-test --entropy` with a seven-byte quota every 30 ms. The interactive data disk retained its checksum. Pruning removed nine obsolete images and archives (485452800 bytes).

**M34 local verification.** Formatting, 98 host tests, image construction and cross-compilation of the three host tools for Linux passed. Debug and release-safe builds passed on MMIO and PCI. Without a random device, MMIO debug and PCI release-safe passed as well. All 12 boots passed 8 kernel and 42 user suites. All 18 offline disk checks passed. The [two new suites](../user/apps/linux_tests.zig) cover library constructors, TLS, dynamic loading, RELRO, Alpine shell pipelines, private file mapping, protection changes, copy-on-write, guard pages, EOF signals and heap splits. Six additional invalid interpreter cases preserve the original image and descriptor flags. On a separate PCI shell the interpreter listed the expected startup libraries, the dynamic probe loaded its plugin and Alpine BusyBox piped output to Cater's cat. A fresh package directory restored all six pinned dependencies from the global cache. A transient Windows toolchain read failure cleared on retry.

The [cache cleaner](../tools/prune.zig) also covers project binaries, objects and debug files. A rebuild exposed five cached test steps pointing to missing executables. After refreshing their manifests, the cleaner now protects compiler outputs referenced by any local manifest and invalidates a retired archive's run record before removing the archive. Tests cover companion files, unrelated files and retained manifests. The corrected preview and deletion agreed on 15 files (72342521 bytes). The next preview was empty. Host tests and the normal image rebuilt successfully. Four more boots on MMIO debug and PCI release-safe passed all suites and six disk checks after cleanup. The interactive disk retained its checksum.

**M35 local verification.** Interactive PCI checks passed for `threads` with four and sixteen workers, invalid counts, and the static and dynamic musl probes with `--threads`, `--futex` and `--lifecycle`. Both probes also verified writeback after four threads faulted and updated the same twelve file pages. The SDK checks 72 successive joins, stack range reuse and shutdown during a native channel read. Formatting, 100 host tests, the 27-program image and the three Linux host tool cross-compiles passed. Transient Windows reads of Zig library sources cleared on retry. Debug and release-safe boots passed on both MMIO and PCI, plus MMIO debug and PCI release-safe without entropy. All 12 final boots passed 8 kernel and 46 userspace suites with 18 offline disk checks. This exercises M31–M35 together. Two cleanup passes retired 300 obsolete build files (1,950,248,587 bytes). The interactive disk checksum stayed unchanged. [Hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/50627490944) passed on Windows and Ubuntu, including the four-hart MMIO, optimized and PCI boots.

**M25 watch item.** An earlier optimized bridged PCI boot faulted during a context switch in the forked echo test. The exit path now keeps interrupts masked until the final switch and invalidates shared stack translations before reuse. The precise trigger remains unconfirmed. Suite 17 now runs four rounds per boot. The fault did not recur in the final matrix, a second pair of optimized PCI boots or the separate 32-connection run.

**Watch item.** The intermittent bridged PCI DHCP timeout recurred during M21 testing with two transmitted frames, no received frames and no interrupts. A retry passed. With the [startup changes](vfs-and-drivers.md#device-and-interrupt-ownership), a separate test build that suppressed the first RX wakeup recovered the queued reply and completed the suites. The original timeout's cause remains unconfirmed.

Update this file with every completed task as required by [AGENTS.md](../AGENTS.md#4-git-development-workflow). Move work between sections as its status changes and keep unchecked items specific enough to test.

**M36 local verification.** Formatting, 106 host tests, the 27-program image, and cross-compilation of the three Linux host tools passed. A transient Windows read failure in the Zig standard library cleared on retry. Both musl probes verified datagram options, error returns, peek, truncation, batch prefixes and retries against the host echo peer. The SDK filled the four-slot queue and verified the overflow count on a later empty packet. Debug and release-safe builds passed on both MMIO and PCI. All eight boots passed 8 kernel and 47 user suites with 12 offline disk checks. Interactive PCI checks verified metadata and stdout redirection. Cleanup retired 254 obsolete files (1,216,078,576 bytes). The interactive disk checksum stayed unchanged. Hosted CI is deferred to combined socket and IPC acceptance.

**M37 local verification.** Formatting, 109 host tests, the 28-program image and cross-compilation of all three Linux host tools passed. The boot report checker now validates suite numbers, titles, order and totals at runtime. Kernel fault injection checked every pipe and socket pair allocation and verified reservation rollback. Both musl builds exercised control truncation, peek, full descriptor tables, failed copies, close-on-exec, interrupted timed waits, concurrent senders, SIGPIPE and chain teardown. The final debug and release-safe runs on MMIO and PCI passed all 8 kernel and 51 user suites on eight boots, plus 12 offline disk checks. An interactive PCI guest verified binary comparison, pipelines, error exits and repeated lifetime probes. Cleanup retired 280 obsolete files (1,721,218,262 bytes). The interactive disk checksum stayed unchanged. Hosted CI is deferred to M38.

**M38 combined local verification.** Formatting, 114 host tests, the 28-program image and cross-compilation of the three Linux host tools passed. Transient Windows reads of Zig library files cleared on retry. A stopped PCI test left a temporary image which was removed before restarting the full check. All six final configurations passed. Debug and release-safe ran on MMIO and PCI, plus debug MMIO and release-safe PCI without an entropy device. Each of 12 boots passed 8 kernel and 56 user suites. The 18 offline disk checks passed. Each musl build exchanged descriptors after exec, exercised a one-slot backlog with four concurrent clients and 48 connections, and checked error rollback, reconnects and shutdown. Kernel fault injection covered all eight allocations through a queued send and shutdown during the accept copy. Both BusyBox shells ran named file transfers. Interactive PCI checks confirmed binary comparison, preserved files on name conflicts, timed cleanup and a live listener in netstat. Cleanup retired 376 obsolete files (2,258,063,368 bytes). The interactive disk checksum stayed unchanged. The [M36–M38 GitHub run](https://github.com/0x1ce3/cater/actions/runs/50637985953) passed both Windows and Ubuntu host jobs and the four-hart QEMU job on commit `ef2c331`.

**M39 local verification.** Formatting, 120 host tests, the 29-program image and cross-compilation of all three Linux host tools passed. A new regression reproduced a spurious UDP read edge on peek. After separating reader wakeups from input notifications, TCP and UDP peek checks passed on both boots of debug and release-safe MMIO and PCI. Each of eight final boots passed 8 kernel and 62 user suites. All 12 offline disk checks passed. Kernel fault injection covered each allocation, a concurrent write or timer replacement during read, and a changed interest during partial output. Both musl builds exercised the 64-entry limit, simultaneous one-shot waiters, aliases, fd reuse, nested timers and interruption. The SDK exchanged epoll, counter and timer descriptors and both servers passed live traffic checks. Interactive PCI checks exercised `events` with short periods, invalid arguments and piped output. Cleanup retired 292 obsolete files (2,209,864,401 bytes). The interactive disk checksum stayed unchanged. Hosted CI is deferred to M40.
