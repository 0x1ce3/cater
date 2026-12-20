[English](README.md) | [简体中文](README.zh-CN.md)

# Cater Kernel

Cater is a 64-bit operating system kernel written in Zig 0.17.1. It runs on RISC-V 64 in supervisor mode on QEMU’s `virt` machine. After boot, `/bin/init` starts an interactive shell.

## Features

- The **preemptive scheduler** runs across four harts by default. User programs can use a subset of the Linux RISC-V syscall ABI or the native Cater API for capability handles, shared memory and channel IPC.
- The **virtual filesystem** provides a read-only boot archive at `/`, temporary storage at `/tmp`, devices at `/dev` and a separate FAT32 disk at `/data`.
- The **userspace** image includes `init`, `sh`, `ls`, `cat`, `echo` and `utest`. The shell supports pipelines, output redirection, `cd`, `pwd`, `rm` and `sysinfo`.
- A **buddy allocator** manages physical frames and a slab allocator backs the kernel heap. Each process has its own page tables with copy-on-write support, W^X mappings and user copies that keep `SUM=0`.
- **Limine** supplies boot information. The kernel discovers the UART, PLIC and VirtIO-MMIO devices through the device tree and uses Flanterm for framebuffer output. The HAL isolates CPU-specific code.

## Prerequisites

- **Zig** `0.17.1`
- **QEMU** (`qemu-system-riscv64`) with EDK2 RISC-V 64 UEFI firmware (`edk2-riscv64-code.fd` / `RISCV_VIRT_CODE.fd`)
- **Git**

## Quick Start

```sh
# 1. Install local Git pre-commit formatting hook
zig build setup-hooks

# 2. Verify code formatting and run native host unit tests
zig build fmt-check
zig build test

# 3. Build kernel ELF, 6 U-mode ELF apps, initrd.tar & 64 MiB GPT/FAT32 UEFI image
zig build

# 4. Run 8 kernel and 8 userspace suites twice on 4 harts to verify persistence
zig build test-qemu

# 5. Launch interactive QEMU booting PID 1 /bin/init -> interactive /bin/sh
zig build run
```

> `tools/qemu_runner.zig` automatically searches standard Windows (`C:\Program Files\qemu\share\`) and Linux (`/usr/share/qemu-efi-riscv64/`, `/usr/share/qemu/`) EDK2 paths. Override with `-Dfw-code=<path>` and `-Dfw-vars=<path>` if installed elsewhere.

## Saving files

On the first `zig build run`, the launcher creates `cater-data.img` in the project root. Try these commands in the shell.

```sh
echo hello > /data/note.txt
echo Cater >> /data/note.txt
cat /data/note.txt
poweroff
```

Run `zig build run` again and use `cat /data/note.txt` to read both lines. Use `rm /data/note.txt` to delete the file.

The data disk supports up to 128 files in one directory. Use 8.3 names made of ASCII letters, digits, hyphens and underscores. The boot image stays read-only. Automated tests use a temporary disk. To back up your files, shut down QEMU before copying `cater-data.img`.

## Documentation

- [AGENTS.md](AGENTS.md) — Contributor & AI agent engineering handbook
- [docs/architecture.md](docs/architecture.md) — Layered kernel architecture & roadmap
- [docs/boot-and-hal.md](docs/boot-and-hal.md) — Limine handoff, `BootInfo` contract & multi-arch porting guide
- [docs/memory-management.md](docs/memory-management.md) — HHDM, Buddy PMM, Slab heap & VMAR/VMO design
- [docs/concurrency-and-smp.md](docs/concurrency-and-smp.md) — Per-CPU state, 7-rank lock hierarchy & SMP scheduler
- [docs/object-and-ipc.md](docs/object-and-ipc.md) — Reference-counted objects, capability handles & Channel IPC
- [docs/userspace-and-syscalls.md](docs/userspace-and-syscalls.md) — U-mode isolation, CoW/`SUM=0` `usercopy`, ELF64 loader & dual syscall tables
- [docs/vfs-and-drivers.md](docs/vfs-and-drivers.md) — VFS (`FileObject`, `tarfs`/`ramfs`/`devfs`/`fatfs`/`pipe`), initrd & PLIC UART RX
- [docs/coding-style-and-git.md](docs/coding-style-and-git.md) — Zig style conventions, comments & Git branching workflow

## License

Licensed under the [MIT License](LICENSE).
