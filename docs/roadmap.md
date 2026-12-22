# Cater roadmap

Cater boots RISC-V 64 on QEMU `virt`. The latest completed feature milestone
is **M68**. The repository maintenance work below has no feature number.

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

## Repository maintenance

**Locally verified.** Guest tests have their own
entry points in [src/ktest](../src/ktest/) and [user/tests](../user/tests/).
Host tests use four roots. The build keeps the installed program names and
the existing syscall numbers. Changes also cover command parsing, TCP stream
ownership, test reports, documentation, commit checks and CI selection.

This work does not extend the guest ABI. Architecture ports, device hotplug
and additional Linux compatibility remain separate projects.

## M69 in progress

**AArch64 on QEMU virt.** The port now boots four CPUs through Limine, runs
EL0 programs with the native and Linux interfaces and discovers a GICv3,
PL011, RTC, VirtIO MMIO and PCI devices. The page walker is shared with
RISC-V. Each HAL owns its descriptors, exception frames and context switches.

**Local checks.** Both targets built and passed host tests. Each completed
two default boots with all eight kernel and 272 guest suites, recovery and an
unchanged boot image. AArch64 PCI INTx also passed with the firmware clock.
Repeat acceptance after the CPU initialization cleanup and MSI-X work.
Hosted CI has not run on this branch.

**Remaining work.** Verify PCI assignments, MSI-X translation, terminal
input, multiple networks and negative fixtures. Document the platform
requirements and run the existing RISC-V device matrix before merging.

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

- Passed locally on Windows with Zig 0.17.1, using one build job at a time.
  Formatting, 366 host tests, debug and safe images, normal and safe QEMU,
  PCI resource assignment, APLIC, IMSIC, mixed MSI-X and INTx fallback passed.
  Multi-link, multicast and IPv6 checks passed over both MMIO and PCI.
- The documentation links, commit checks, workflow selection tests and actionlint passed.
- The isolated M1–M68 migration preserved the trees and parent order of
  all 436 commits. The published branches retain their original history.
- The maintenance merge requests full hosted acceptance. Check the
  [CI runs](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
  for both host platforms and all twelve guest configurations.

## History

The [milestone checklist](history/milestones.md) records each completed scope.
Historical test totals describe the version that was tested.

| Verification notes | Area |
| --- | --- |
| [Through M30](history/verification/m01-m30.md) | Early CI, networking and persistent files |
| [M31–M44](history/verification/m31-m44.md) | Linux programs, threads, IPC and timers |
| [M45–M54](history/verification/m45-m54.md) | Limits, scheduling, terminals and clocks |
| [M55–M68](history/verification/m55-m68.md) | Networking, hardware, file operations and logging |
