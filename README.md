[English](README.md) · [简体中文](README.zh-CN.md)

# Cater Kernel

[![CI](https://github.com/0x1ce3/cater/actions/workflows/ci.yml/badge.svg)](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
[![Cater sources](https://img.shields.io/badge/Cater_sources-MIT-blue)](LICENSE) [![Default kernel](https://img.shields.io/badge/default_kernel-GPLv2-blue)](DISTRIBUTION.md)

Cater is a 64-bit operating system kernel written in Zig. It boots on QEMU
`virt` for RISC-V 64 and AArch64, and on QEMU `q35` for x86-64. It starts
four CPUs and opens a serial shell. Run Cater programs and selected Linux
binaries in the same session.

[Getting started](docs/getting-started.md) · [Documentation](docs/README.md) · [Roadmap](docs/roadmap.md) · [Contributing](CONTRIBUTING.md)

## Features

- **Processes** use isolated page tables, copy-on-write fork, preemptive scheduling, threads and CPU affinity.
- **Two syscall interfaces** support native capabilities and IPC alongside a target-specific Linux ABI subset tested with musl, glibc and BusyBox.
- **Storage** includes a read-only boot archive, a [volatile ext2 volume](docs/guides/storage.md#temporary-files) and a persistent data disk. FatFs provides [FAT12, FAT16, FAT32 and exFAT](docs/guides/storage.md#choosing-a-fat-disk). New disks include a recovery log. Use [ext2, ext3 or ext4](docs/guides/storage.md#using-ext2) for Unix modes, hard links and symbolic links. Add an [ISO 9660 or NTFS image](docs/guides/storage.md#importing-read-only-media) at `/media` to copy files into the guest.
- **Networking** covers IPv4 and IPv6, multiple Ethernet links, local sockets, UDP, TCP and DNS.
- **Devices** are discovered at boot. VirtIO uses MMIO or PCI on `virt` and PCI on `q35`. Interrupts use PLIC, APLIC or IMSIC on RISC-V, GICv3 with ITS on Arm and local APIC with I/O APIC on x86-64.

RISC-V 64 remains the default. The
[capability matrix](docs/capabilities.md) lists tested commands and limitations.

## Prerequisites

Install Git and **Zig 0.17.1**. Install `qemu-system-riscv64`,
`qemu-system-aarch64` or `qemu-system-x86_64` with user networking,
the matching EDK2 firmware (OVMF for x86-64)
and the Bochs display ROM. The first build fetches pinned dependencies.

See the [setup guide](docs/getting-started.md) for Ubuntu packages,
Windows firmware paths and manual overrides.

## Quick start

From a terminal on the host, run

```sh
git clone https://github.com/0x1ce3/cater.git
cd cater
zig build -j1
zig build run -j1
```

| Guest | Build and boot | Installed image under `zig-out/img/` |
| --- | --- | --- |
| RISC-V 64 | `zig build run -j1` | `cater-riscv64.img` |
| AArch64 | `zig build run -Darch=aarch64 -j1` | `cater-aarch64.img` |
| x86-64 | `zig build run -Darch=x86_64 -j1` | `cater-x86_64.img` |

`-Ddata-fs` selects `fat12`, `fat16`, `fat32` (default), `exfat`, `ext2`, `ext3` or `ext4`. Each format uses a separate disk. For example, `zig build run -j1 -Ddata-fs=ext4` uses `cater-ext4.img`.

Use the same `-Darch` option with `zig build`, `test` and `test-qemu`.
Run builds and guests sequentially on one host.

Once `cater:/$` appears, try these commands in the guest.

```sh
ps
ls /bin
busybox uname -a
netinfo -a
echo Cater > /data/hello
cat /data/hello
```

Files under `/tmp` disappear at shutdown. Files under `/data` persist in
`cater-fat32.img` by default between interactive runs. Stop QEMU before
[checking the disk](docs/guides/storage.md#checking-a-data-disk).

## Tests

```sh
zig build fmt-check -j1
zig build test -j1
zig build test-qemu -j1
```

The host tests run without QEMU. The guest test boots twice on a temporary
disk and verifies the kernel, user programs and recovery after an interrupted
write. Run one QEMU test at a time on a given host. The platform runner
can swap firmware between two QEMU releases and verify the saved logs offline.

[All test commands](docs/development/testing.md) · [Compare QEMU and firmware versions](docs/development/testing.md#comparing-installations) · [Continuous integration](docs/development/ci.md)

## Project layout

| Path | Contents |
| --- | --- |
| [kernel](kernel/) | Kernel, shared ABI, HAL and kernel integration tests |
| [userspace/apps](userspace/apps/) | Shell and commands |
| [userspace/sdk](userspace/sdk/) | Userspace SDK and startup code |
| [userspace/tests](userspace/tests/) | Native guest integration tests |
| [userspace/probes/linux](userspace/probes/linux/) | Linux ABI probes and shared libraries |
| [tools](tools/) | Image builders, QEMU runner, checks and cache maintenance |

## Explore

- [Kernel architecture](docs/architecture/overview.md) and [SMP synchronization](docs/architecture/concurrency-and-smp.md)
- [Linux syscall reference](docs/userspace/linux-abi.md) and [native calls](docs/userspace/native-abi.md)
- [Networking](docs/guides/networking.md), [file operations](docs/guides/io.md) and [persistent storage](docs/guides/storage.md)
- [Run GNU programs and test glibc threads and futex waits](docs/guides/linux.md#gnu-programs)
- [Configure startup, service dependencies and readiness with `svc`](docs/guides/services.md)
- [Shell and terminal sessions](docs/guides/terminal.md) and [system monitoring](docs/guides/monitoring.md)

## Contributing

Read the [contribution guide](CONTRIBUTING.md) for branch names, tests and
commit conventions. See the [roadmap](docs/roadmap.md) for open work.

## License

Cater source code uses the [MIT License](LICENSE). The default linked
kernel and ext tools include GPL components of lwext4. The default kernel
also includes NTFS-3G. Distribute these builds under GPLv2 with matching
sources. Use `-Dext4=false` to omit the GPL modules and NTFS-3G. See the [distribution instructions](DISTRIBUTION.md) for both
profiles, source collection and independent boot image components.
