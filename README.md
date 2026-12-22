[English](README.md) · [简体中文](README.zh-CN.md)

# Cater Kernel

[![CI](https://github.com/0x1ce3/cater/actions/workflows/ci.yml/badge.svg)](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Cater is a 64-bit operating system kernel written in Zig. It boots on QEMU
`virt` for RISC-V 64 and AArch64, starts four CPUs and opens a serial shell. Run Cater programs and selected Linux binaries in the same session.

[Getting started](docs/getting-started.md) · [Documentation](docs/README.md) · [Roadmap](docs/roadmap.md) · [Contributing](CONTRIBUTING.md)

## Features

- **Processes** use isolated page tables, copy-on-write fork, preemptive scheduling, threads and CPU affinity.
- **Two syscall interfaces** support native capabilities and IPC alongside a target-specific Linux ABI subset tested with musl and BusyBox.
- **Storage** includes a read-only boot archive, temporary RAM storage and a persistent, journaled FAT32 volume.
- **Networking** covers IPv4 and IPv6, multiple Ethernet links, local sockets, UDP, TCP and DNS.
- **Devices** are discovered at boot. VirtIO devices use MMIO or PCI, with PLIC, APLIC or IMSIC on RISC-V and GICv3 with ITS on AArch64.

RISC-V 64 remains the default. The
[capability matrix](docs/capabilities.md) lists tested commands and limitations.

## Prerequisites

Install Git and **Zig 0.17.1**. Install `qemu-system-riscv64` or
`qemu-system-aarch64` with user networking, the matching EDK2 firmware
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

For AArch64, run `zig build -Darch=aarch64 -j1` and
`zig build run -Darch=aarch64 -j1`. The images are
`zig-out/img/cater-riscv64.img` and `zig-out/img/cater-aarch64.img`.
Use the same `-Darch` option with `test` and `test-qemu`. Run builds and
guests sequentially on one host.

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
`cater-data.img` between interactive runs. Stop QEMU before
[checking the disk](docs/guides/storage.md#checking-a-data-disk).

## Tests

```sh
zig build fmt-check -j1
zig build test -j1
zig build test-qemu -j1
```

The host tests run without QEMU. The guest test boots twice on a temporary
disk and verifies the kernel, user programs and recovery after an interrupted
write. Run one QEMU test at a time on a given host.

[All test commands](docs/development/testing.md) · [Continuous integration](docs/development/ci.md)

## Project layout

| Path | Contents |
| --- | --- |
| [src](src/) | Kernel, shared ABI, HAL and kernel integration tests |
| [user/apps](user/apps/) | Shell and commands |
| [user/lib](user/lib/) | Userspace SDK and startup code |
| [user/tests](user/tests/) | Native guest integration tests |
| [user/linux](user/linux/) | Linux ABI probes and shared libraries |
| [tools](tools/) | Image builders, QEMU runner, checks and cache maintenance |

## Explore

- [Kernel architecture](docs/architecture/overview.md) and [SMP synchronization](docs/architecture/concurrency-and-smp.md)
- [Linux syscall reference](docs/userspace/linux-abi.md) and [native calls](docs/userspace/native-abi.md)
- [Networking](docs/guides/networking.md), [file operations](docs/guides/io.md) and [persistent storage](docs/guides/storage.md)
- [Shell and terminal sessions](docs/guides/terminal.md) and [system monitoring](docs/guides/monitoring.md)

## Contributing

Read the [contribution guide](CONTRIBUTING.md) for branch names, tests and
commit conventions. See the [roadmap](docs/roadmap.md) for open work.

## License

Cater is distributed under the [MIT License](LICENSE).
