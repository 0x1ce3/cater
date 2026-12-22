[English](README.md) · [简体中文](README.zh-CN.md)

# Cater Kernel

[![CI](https://github.com/0x1ce3/cater/actions/workflows/ci.yml/badge.svg)](https://github.com/0x1ce3/cater/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

Cater is a 64-bit operating system kernel written in Zig. It boots on the
RISC-V QEMU `virt` machine, starts four harts and opens a shell on the serial
console. Run Cater programs and selected Linux binaries in the same session.

[Getting started](docs/getting-started.md) · [Documentation](docs/README.md) · [Roadmap](docs/roadmap.md) · [Contributing](CONTRIBUTING.md)

## Features

- **Processes** use isolated page tables, copy-on-write fork, preemptive scheduling, threads and CPU affinity.
- **Two syscall interfaces** support native capabilities and IPC alongside a Linux RISC-V subset tested with musl and BusyBox.
- **Storage** includes a read-only boot archive, temporary RAM storage and a persistent, journaled FAT32 volume.
- **Networking** covers IPv4 and IPv6, multiple Ethernet links, local sockets, UDP, TCP and DNS.
- **Devices** are discovered at boot. VirtIO devices use MMIO or PCI, with PLIC, APLIC and IMSIC interrupt configurations.

RISC-V 64 is the working target. Other architectures are planned. The
[capability matrix](docs/capabilities.md) lists tested commands and limitations.

## Prerequisites

Install Git and **Zig 0.17.1**. To boot the image, install
`qemu-system-riscv64` with user networking, RISC-V EDK2 firmware and the
Bochs display ROM. The first build fetches pinned dependencies.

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

The disk image is written to `zig-out/img/cater-riscv64.img`. The examples
limit build concurrency for smaller machines. Adjust `-j1` to suit your host.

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
