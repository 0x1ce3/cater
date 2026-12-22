# Cater roadmap

Cater boots RISC-V 64 and AArch64 on QEMU `virt`. The latest locally
verified feature milestone is **M69**.

[Current capabilities](#current-capabilities) · [Open work](#open-work) · [Verification](#verification) · [History](#history)

## Current capabilities

The [capability matrix](capabilities.md) lists working commands, platform
requirements and limitations. Use the [guest guides](README.md#using-the-guest)
for reproducible examples.

| Completed | Scope |
| --- | --- |
| M1–M12 | Boot, memory, SMP, scheduling, objects, the first shell and both syscall interfaces |
| M13–M26 | Storage, PCI, Ethernet, IPv4, socket services and event waits |
| M27–M30 | FAT32 recovery, file tools, mapped files and offline inspection |
| M31–M42 | Linux executables, signals, threads, local IPC, events and job control |
| M43–M54 | CPU accounting, timers, resource limits, scheduling, terminals and monitoring |
| M55–M60 | Loopback, multicast, IPv6, multiple links and routing queries |
| M61–M64 | PCI resource assignment and external interrupt delivery |
| M65–M68 | File transfers, locks, watches and system logging |
| M69 | AArch64 on QEMU `virt` with both user interfaces and device suites |

## Repository maintenance

**Locally verified.** Guest tests have their own
entry points in [src/ktest](../src/ktest/) and [user/tests](../user/tests/).
Host tests use four roots. The build keeps the installed program names and
the existing syscall numbers. Changes also cover command parsing, TCP stream
ownership, test reports, documentation, commit checks and CI selection.

## M69 completed locally

**AArch64 on QEMU virt.** Four CPUs boot through Limine. EL0 programs use
the native and Linux interfaces. The guest discovers GICv3, PL011, RTC,
VirtIO MMIO and PCI devices. The page walker is shared with RISC-V.
Each HAL owns its descriptors, exception frames and context switches.

**Verification and limits.** Both targets passed the local matrix.
[M69 verification](history/verification/m69.md) records the device tests,
one scheduling failure that passed on repetition and the remaining
hardware limits. Hosted CI is pending.

## M70 in progress

The x86_64 Linux and native user archive builds with a matching SDK,
musl runtime and two pinned BusyBox executables. Host tests passed with all
three ABI selections. All 61 ELF files in the new archive identify x86-64.
Kernel entry, platform devices and guest execution remain to be verified.

## Open work

The following items remain outside M69.

- **Userspace compatibility.** Track [Linux ABI gaps](userspace/overview.md#system-calls-used-by-the-fixtures), including priority-inheritance futexes and additional C runtimes.
- **PCIe.** Add conventional MSI and hotplug while preserving INTx fallback.
- **Architecture ports.** Bring up x86_64 after AArch64 acceptance with the shared `BootInfo` contract. LoongArch64 remains a longer-term HAL target.

### Proposed next milestone

M70 would extend the same functionality to x86_64. Add CPU initialization,
platform discovery, user and kernel ABIs, pinned Linux fixtures and image
support. Verify host tests, both boots, recovery and device fixtures across
all three architectures.

## Verification

The [test guide](development/testing.md) describes local gates.
[CI](development/ci.md) describes change selection and full acceptance.

- Formatting, 377 host tests per target, image builds and the 12 RISC-V and
  10 AArch64 QEMU configurations passed on Windows with Zig 0.17.1 and `-j1`.
  Each complete guest run required eight kernel and 272 user suites on both
  boots, recovery and an unchanged filesystem digest.
- Documentation links, workflow selection tests and local commit checks passed.
- The isolated M1–M68 migration preserved all 436 trees and parent order.
- The M69 merge requests full [hosted acceptance](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
  after publication by the maintainer.

## History

The [milestone checklist](history/milestones.md) records each completed scope.
Historical test totals describe the version that was tested.

| Verification notes | Area |
| --- | --- |
| [Through M30](history/verification/m01-m30.md) | Early CI, networking and persistent files |
| [M31–M44](history/verification/m31-m44.md) | Linux programs, threads, IPC and timers |
| [M45–M54](history/verification/m45-m54.md) | Limits, scheduling, terminals and clocks |
| [M55–M68](history/verification/m55-m68.md) | Networking, hardware, file operations and logging |
| [M69](history/verification/m69.md) | AArch64 and RISC-V regression testing |
