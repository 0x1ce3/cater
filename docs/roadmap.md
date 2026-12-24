# Cater roadmap

Cater boots RISC-V 64 and AArch64 on QEMU `virt` and x86-64 on QEMU
`q35`. RISC-V 64 is the default. The local three-architecture matrix
covers both syscall interfaces and the same kernel and userspace suites.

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
| M70 | x86-64 on QEMU `q35`, ACPI discovery and three-target acceptance |
| M71 | Multiple QEMU and firmware versions, interrupt and exchange tests |
| M72 | PID 1 supervision, persistent services and shell control |
| M73 | GNU loader, glibc tools, NPTL, clone3 and atomic futex wake operations |
| M74 | Separate writable ext2 volumes, owner permissions, hard links and symbolic links |
| M75 | lwext4, interrupted write recovery, temporary Unix links and two build profiles |
| M76 | FatFs for the EFI partition and four writable data formats, shared disk recovery and raw exports |
| M77 | Persistent service controls, dependency ordering, readiness notifications and bounded waits |
| M78 | Linux vector futex waits, clone TLS and shared glibc and musl synchronization tests |
| M79 | Crossed emulator and firmware tests, service evidence and offline report verification |
| M80 | Read-only ISO 9660 and NTFS imports alongside all seven writable formats |
| M81 | Volatile ext2, sparse detached files and named sockets on ext volumes |
| M82 | Cater source layout, acyclic dependencies, clean production images and persistent disk selection |

## Repository maintenance

**Locally verified.** Guest tests have their own
entry points in [kernel/tests](../kernel/tests/) and [userspace/tests](../userspace/tests/).
Host tests use six unit-test roots plus a separate dependency scan. The build keeps the installed program names and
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
hardware limits. The integrated [hosted run](https://github.com/0x1ce3/cater/actions/runs/51225994279) passed after M70.

## M70 completed locally

**x86-64 on QEMU Q35.** Four CPUs start through OVMF and Limine. The HAL
provides local APIC timers, isolated user state, CR3 switching and TLB
invalidation. ACPI discovery supplies PCI windows and interrupt routes.
The Linux personality accepts x86-64 calls and the native ABI is shared.

**Verification and limits.** The [M70 report](history/verification/m70.md)
covers the three-target matrix, file exchange and rejection of foreign
executables in all six directions. Each installed image contained 61 ELF
files for its target. Q35 requires PCI VirtIO and the supported static
DSDT layout. Hosted acceptance passed on the published merge.

## M71 completed locally

**Platform compatibility.** The [profile runner](development/testing.md#comparing-installations)
records the selected QEMU executable and firmware files, hardware reports
and both boot transcripts. A six-boot exchange checks all three executable
formats on a private disk. The launcher recognizes different EDK2 file
names and pairs templates within one installation.

**Checks and limits.** Three guests passed exchange, interrupt delivery
and recovery on QEMU 10.2.0 and 11.2.0. The [M71 report](history/verification/m71.md)
includes separate OVMF bank sizes, firmware identifiers and host gates.
[Hosted QEMU](https://github.com/0x1ce3/cater/actions/runs/51300867917)
stopped at Linux flash bank replacement. M72 includes the fix and a
regression test. The guests require coherent DMA and supported PCI layouts.

## M72 completed locally

**Service management.** [PID 1](userspace/processes.md#service-supervision)
reaps children, keeps the console available and supervises up to eight
foreground programs. [svc](guides/services.md) manages running services
and installs a validated startup file on the data disk.

**Checks and limits.** The [M72 report](history/verification/m72.md)
records two normal boots and two self-test boots on each target.
[Hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51307068707)
passed host, RISC-V and x86-64 checks. Both Arm groups reached suite
269 of 272 before the 120-second watchdog expired. The M74 launcher
allows 240 seconds for each self-test boot. Service control is single-user.
Dependency ordering and tracking detached daemons remain open.

## M73 completed locally

**GNU runtime.** The [GNU programs](guides/linux.md#gnu-programs) use
the pinned loader and libraries alongside the existing musl programs.
[Process creation](userspace/processes.md#threads-and-futexes) accepts
versioned clone requests. A single futex operation can update a word
and wake two queues.

**Checks and limits.** The [M73 report](history/verification/m73.md)
records 401 host tests per target, three images and six boots with 278
user suites each. [Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51310261442)
passed on both host platforms and all six guest groups. The guest has
a fixed runtime set. PI futexes, PID descriptors and namespace TID
assignment remain unsupported.

## M74 completed locally

**Persistent storage.** The optional [ext2 disk](guides/storage.md#using-ext2)
supports owner mode checks, links, sparse files and directory moves.
Linux and SDK callers share one path walker. Existing FAT32 data disks
remain the default and keep their own recovery and mapping support.

**Checks and limits.** The [M74 report](history/verification/m74.md)
records 406 host tests per target, three image builds, 18 matrix boots
and independent checks of
three additional two-boot disks with e2fsprogs. The supported
ext2 layout has one group, 4 KiB blocks and no journal. Shared writable
mappings remain specific to FAT32. [Hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51350433167) passed.

## M75 completed locally

**Ext filesystems.** [lwext4](subsystems/filesystem.md#ext2) handles
ext2, ext3 and ext4. New images carry a separate redo log. Imported
images can be copied into this format. The [distribution guide](../DISTRIBUTION.md)
covers the default GPLv2 combined binaries and the lean build.
Temporary files support symbolic and hard links and owner permissions.

**Checks and limits.** The [M75 report](history/verification/m75.md)
covers the three guest architectures, Linux-formatted disks, host fault
injection and independent filesystem checks. Raw imported images can
need offline repair after interruption. Shared writable mappings remain
specific to FAT32. [Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51369058648) passed.

## M76 completed locally

**FAT filesystems.** [FatFs](guides/storage.md#choosing-a-fat-disk) formats
the boot partition and provides FAT12, FAT16, FAT32 and exFAT data volumes.
The FAT and ext adapters share a sector log. The host tools inspect disks
and copy between raw and protected formats without overwriting the input.
M76 introduced `cater-fat32.img`. [New disks](guides/storage.md#saving-files) use `.cater/disks/`.

**Checks and limits.** The [M76 report](history/verification/m76.md)
covers interrupted writes, Linux interoperability and the two build
profiles. Writable FAT data disks require the recovery area. Unix links
and mode bits require ext or temporary storage.
[Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51381438569) passed.

## M77 completed locally

**Service reliability.** [PID 1](userspace/processes.md#service-supervision)
validates prerequisites before publishing a plan and stops dependents
when a required service exits. [The client](guides/services.md) can
enable or disable an entry, acknowledge startup and wait for readiness.

**Checks and limits.** The [M77 report](history/verification/m77.md)
covers two ordinary boots and two self-test boots per target. Services
must stay in the foreground. A readiness acknowledgement covers startup
only. [Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51381765234) passed.

## M78 completed locally

**Linux synchronization.** [Process creation](userspace/processes.md#threads-and-futexes)
can supply a child TLS base independently of the stack. A Linux caller
can wait on up to 128 futex words. One completion covers the whole
vector and preserves the original index across requeue.

**Checks and limits.** The [M78 report](history/verification/m78.md)
covers process TLS, signals, shared memory, deadlines and partial
registration errors in all three guests. Vector waits support 32-bit
words. [Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51487263499) passed.

## M79 completed locally

**Platform comparison.** The [profile runner](development/testing.md#comparing-installations)
checks distinct emulator releases and firmware contents, switches
firmware for interrupt tests and preserves the service logs for offline
verification. Hosted runs check the normal and service transcripts.

**Checks and limits.** The [M79 report](history/verification/m79.md)
covers four QEMU and EDK2 combinations on each guest. The crossed
pairs exercise interrupts. The complete suites use matching packages.
[Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51490968732) passed.

## M80 completed locally

**Read-only imports.** A separate [media disk](guides/storage.md#importing-read-only-media)
can supply files to any writable data format. Both builds read ISO 9660
with lib9660. The full build also reads NTFS through NTFS-3G.

**Checks and limits.** The [M80 report](history/verification/m80.md)
records unchanged source digests, 18 import boots and both source
packages. Use one unpartitioned NTFS volume or primary ISO names with
single extents. [Full hosted acceptance](https://github.com/0x1ce3/cater/actions/runs/51503807955) passed.

## M81 completed locally

**Temporary storage.** [Volatile ext2](guides/storage.md#temporary-files)
reuses the disk driver for `/tmp` and the fallback root. Open files
survive replacement and last unlink in sparse memory. Socket paths
on ext data disks persist across restarts.

**Checks and limits.** The [M81 report](history/verification/m81.md)
covers allocation failures, 105 guest boots and independent Linux checks.
The 64 MiB volume shares memory with the rest of the system. Ext
volumes support private snapshots. Four jobs in the
[hosted run](https://github.com/0x1ce3/cater/actions/runs/51511640717)
failed while fetching pinned dependencies before guest startup.

## M82 completed locally

**Cater as an operating system.** The [component layout](architecture/overview.md)
separates the public ABI, kernel, userspace, host tools and build code.
Import checks cover files and directories at every depth. Production
images omit the guest test suites and probes. New persistent volumes live
in `.cater/disks/`.

**Checks and limits.** The [M82 report](history/verification/m82.md)
covers 440 host checks, nine boot images, all three platforms, both
profiles and independent source rebuilds. Both self-test boots passed
eight kernel and 279 user suites on each target. The original GNU loader
failure with `-Dvirtio-rng=false` also reproduced on M81. The service
fixture supports both entropy configurations. Hosted acceptance is pending.

## Physical boards

**Completed locally.** The [board directory](../boards/README.md) groups
firmware recipes, tests and hardware notes by model. Board packages share
a Python FIT codec and a [Zig serial terminal](../tools/console/main.zig).
The [first port](../boards/milkv_duo_s/README.md#hardware-verification)
reached the Cater shell from RAM and on an unattended microSD cold boot.
The repackaged image matches the tested image byte for byte.
The [local board layout](../boards/README.md#local-board-files) separates
original firmware, verified images and dated captures from disposable
builds. Rebuilding from the retained inputs reproduced the ELF, flat
kernel and FIT exactly. The original media and the board were offline.

**Checks and limits.** The direct entry reached the shell on single-hart
QEMU `virt`. Formatting, host tests, the default image, documentation and
script checks passed. Both standard RISC-V QEMU boots passed eight kernel
and 279 user suites each. The hardware run covered the native archive.
The Zig terminal passed a Windows console and pipe test and a Linux
test with two emulated UARTs, including line endings, disconnect and
terminal restoration. The new terminal still needs a physical adapter
check. Other boards, full guest suites on hardware and hosted checks
are pending.

**Next board milestone.** Discover the SD host from the device tree,
read blocks without writing to the card and compare the boot volume with
the host's file hashes. Recheck cold boot and serial input after probing.

## Local state

**Completed locally.** The [local state guide](development/local-state.md)
defines paths and retention for disks, QEMU logs and physical board records.
Disk lookup no longer checks for aliases of the retired unversioned image.
Existing per-family disks at the repository root still work, and duplicate
paths still block startup.

**Checks and limits.** Formatting, host tests, the default build, documentation
links and script tests passed. Hosted source package checks remain pending.
This host-only change did not exercise guest boots or physical hardware.

**Next storage milestone.** Test disk selection in an isolated checkout
with new, existing and conflicting volumes. Compare file hashes before and
after a rejected launch and verify persistence across architectures.

## Open work

- **Services.** Consider configurable startup deadlines and ongoing health checks.
- **Storage.** Add shared ext file mappings and evaluate further upstream drivers.
- **Userspace compatibility.** Track [Linux ABI gaps](userspace/overview.md#system-calls-used-by-the-fixtures), including priority-inheritance futexes and additional C runtimes.
- **PCIe.** Add conventional MSI and hotplug while preserving INTx fallback.
- **Platforms.** LoongArch64 remains a longer-term HAL target.

### Proposed next milestone

M83 should support shared mappings on ext volumes. Check coherence
between descriptors and mappings, sparse files, truncation, last
unlink and interrupted writeback across all three guests.

## Verification

The [test guide](development/testing.md) describes local gates.
[CI](development/ci.md) describes change selection and full acceptance.

- At M70, formatting, 389 host tests per target and image builds passed on Windows
  with Zig 0.17.1 and `-j1`. The full matrix covered 12 RISC-V, 10 AArch64
  and 9 x86-64 configurations. The 14 dual-boot cases each required eight
  kernel and 272 user suites per boot, recovery and offline disk checks.
- Twelve additional device and clock combinations passed. The 43 configurations
  produced 44 complete suite runs and 31 boots for focused network tests.
  Five separate interactive boots verified cross-architecture file exchange.
- Documentation links, workflow selection tests and local commit checks passed.
- The isolated M1–M68 migration preserved all 436 trees and parent order.
- The published three-architecture tree passed full hosted acceptance.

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
| [M70](history/verification/m70.md) | Q35 and three-architecture regression testing |
| [M71](history/verification/m71.md) | Cross-version boot, interrupts, firmware and disk exchange |
| [M72](history/verification/m72.md) | PID 1 and persistent service control |
| [M73](history/verification/m73.md) | GNU program startup, clone3 and futex operations |
| [M74](history/verification/m74.md) | ext2 disk images, Unix permissions, links and directory moves |
| [M75](history/verification/m75.md) | Library-backed ext volumes, log replay and build profiles |
| [M76](history/verification/m76.md) | FatFs boot and data volumes, recovery and Linux checks |
| [M77](history/verification/m77.md) | Persistent service settings, startup ordering and readiness |
| [M78](history/verification/m78.md) | Linux vector waits, shared wakeups and process TLS |
| [M79](history/verification/m79.md) | Crossed QEMU and EDK2 installations and offline reports |
| [M80](history/verification/m80.md) | Read-only optical and NTFS media, copies and source packages |
| [M81](history/verification/m81.md) | Volatile storage, sparse file lifetime and socket identity |
| [M82](history/verification/m82.md) | Source boundaries, runtime profiles, disk compatibility and three-target regression |
