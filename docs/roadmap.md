# Cater Kernel roadmap

Cater runs on RISC-V 64 under QEMU `virt`. The current milestone is **M18**. See [how to run Cater](../README.md#quick-start) or jump to [current capabilities](#current-capabilities), [open work](#open-work) or [verification](#verification).

| Status | Meaning | Current scope |
| --- | --- | --- |
| Complete | The milestone passed the required local checks. | M1–M18 |
| Implemented, awaiting verification | Code exists and a named acceptance check remains open. | None |
| In progress | Part of a larger feature works. The remaining scope is listed below. | Networking, storage, PCI and Linux compatibility |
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
    tcp -.-> sockets["Proposed<br/>Socket descriptors"]
    classDef complete fill:#e2f6eb,stroke:#218559,color:#103d2a
    classDef planned fill:#f1f5f9,stroke:#64748b,color:#1e293b,stroke-dasharray:5 4
    class core,user,disk,eth,pci,udp,tcp complete
    class sockets planned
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

## Current capabilities

| Area | Try it now | Current boundary |
| --- | --- | --- |
| [Networking](vfs-and-drivers.md#6-networking) | Run `netinfo`, `ping`, `nslookup example.com` or `ping example.com`. | One NIC, one shared ICMP/UDP request slot and one active TCP stream. UDP payloads fit a single frame. DNS returns the first matching IPv4 answer. |
| [TCP client](vfs-and-drivers.md#tcp-client) | [Start a local server](../README.md#networking), then run `httpget http://10.0.2.2:8080/roadmap.md`. | One outstanding segment and a 4096-byte receive window. Plain HTTP/1.0 only. |
| [Storage](vfs-and-drivers.md#verification) | Run `mkdir /data/demo`, `echo hello > /data/demo/greeting` and `cat /data/demo/greeting` after reboot. | FAT32 supports files and directories. An interrupted metadata update can require offline repair. |
| [PCIe](vfs-and-drivers.md#7-pcie-and-virtio-pci) | Start with `zig build run -Dvirtio-pci=true` and run `lspci`. | The firmware assigns BARs and configures bridges. Device interrupts use INTx. |
| [Userspace](userspace-and-syscalls.md) | Run `ls /bin`, `sysinfo` or `echo hello \| cat`. | The SDK covers a subset of Linux calls and a separate native ABI. |

## Open work

**Proposed next milestone — Socket descriptors.** Expose the existing TCP client through Linux-compatible `socket`, `connect`, `read`, `write`, `shutdown` and `close`. Verify descriptor duplication, inheritance, error handling and cleanup with a local server.

- [ ] **Sockets.** Add file descriptor support, then bind, listen, accept, datagram operations and readiness reporting.
- [ ] **Network expansion.** Support concurrent streams, adaptive retransmission and congestion control, out-of-order buffering, IPv6 and DNS fallback over TCP for truncated replies.
- [ ] **Filesystem.** Add FAT32 rename, file-backed memory mappings and recovery checks after interrupted writes.
- [ ] **Userspace compatibility.** Bring up musl and BusyBox and track the Linux syscall gaps exposed by each program.
- [ ] **PCIe.** Add resource assignment, MSI/MSI-X and hotplug.
- [ ] **Architecture ports.** Bring up x86_64 and AArch64 with the shared `BootInfo` contract. LoongArch64 is a longer-term HAL target.

## Verification

| Check | Evidence |
| --- | --- |
| Formatting and build | `zig build fmt-check` and `zig build` produce a bootable image with eleven user programs. |
| Host tests | `zig build test` covers the ABI, memory, storage, packet handling, lease transitions, DNS parsing, TCP state transitions and HTTP request parsing. |
| QEMU | `zig build test-qemu` runs eight kernel and eleven user suites on each of two four-hart boots. The second boot reads the first boot's data and uses a different DHCP subnet. Both query a local DNS fixture and exercise TCP against a loopback server. |
| PCI and optimization | Repeat with `-Dvirtio-pci=true`, `-Doptimize=safe` and both together to cover direct and bridged PCI NICs and optimized kernel stacks. |

The [Actions history](https://github.com/0x1ce3/cater/actions/workflows/ci.yml) records remote results per commit. The [Ubuntu runner repair](https://github.com/0x1ce3/cater/actions/runs/50580752408) verified the explicit RISC-V emulator and Bochs ROM dependencies on the M16 baseline. [M17 CI](https://github.com/0x1ce3/cater/actions/runs/50582012325) passed the Windows and Linux host tests and the QEMU job.

**M18 local verification.** All 39 host tests passed. All four QEMU configurations passed both boots. Each guest sent 3001 bytes and verified 6002 response bytes, both FIN orders and last-handle cleanup. A separate bridged PCI shell run fetched an 8752-byte HTTP body, checked the redirected file on a temporary disk and reconnected after a timeout. A packet capture verified two SYN retransmissions with the same sequence number. Hosted CI for M18 awaits its push.

**Watch item.** One bridged PCI boot timed out during DHCP. Four consecutive PCI test pairs and five independent bridged boots subsequently succeeded. The test now reports RX, TX and IRQ counts on timeout. The cause is unconfirmed.

Update this file with every completed task as required by [AGENTS.md](../AGENTS.md#4-git-development-workflow). Move work between sections as its status changes and keep unchecked items specific enough to test.
