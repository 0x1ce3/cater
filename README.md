[English](README.md) | [简体中文](README.zh-CN.md)

# Cater

**Cater** is a 64-bit, multi-architecture **Hybrid Operating System Kernel** written in **Zig 0.17.1**. It currently targets **RISC-V 64 (`riscv64`, S-mode)** on QEMU (`virt`) while maintaining strict hardware abstraction boundaries designed for future **`x86_64`**, **`aarch64`**, and **`loongarch64`** ports.

## Architectural Highlights

- **Hybrid Kernel Design**: Combines a microkernel core (preemptive SMP thread scheduling, synchronization, reference-counted kernel objects, capability-bearing handles, and bidirectional IPC channels) with modular in-kernel executive subsystems and pluggable ABI personalities (native Object/Capability ABI + planned POSIX/Linux compatibility layer).
- **Multi-Arch Dual-Layer HAL**:
  - **CPU/ISA Layer (`src/hal/arch/<arch>`)**: Statically bound and verified at compile time via Zig `comptime` contracts (zero virtual-dispatch overhead on MMU, traps, CSRs, context switch, and Per-CPU registers). Core kernel packages never branch on `builtin.cpu.arch`.
  - **Platform/Driver Layer (`src/drivers/`)**: Runtime hardware discovery via Flattened Device Tree (`libfdt`, ACPI-ready) and VTable driver interfaces (NS16550A UART, PLIC, Flanterm framebuffer terminal, SiFive Test/Poweroff).
- **64-Bit Higher-Half + HHDM**: Runs in the higher half (`0xFFFFFFFF80000000`, `.code_model = .medany`) with Sv48/Sv39 auto-negotiation, strict W^X kernel section remapping, and a full Higher-Half Direct Map of physical RAM.
- **3-Tier Industrial Memory Management**:
  1. **Physical Memory**: Per-frame `PageFrame` metadata array (with atomic refcounts) paired with an intrusive Buddy Allocator (`4 KiB`–`4 MiB`).
  2. **Kernel Heap**: Size-class Slab allocator + typed object caches implementing Zig's `std.mem.Allocator`.
  3. **Virtual Memory**: Architecture-independent `VmObject` (VMO) and `std.Treap`-backed `VmAddressRegion` (VMAR) decoupled from HAL page tables.
- **Day-1 Native SMP**: Boots and schedules across 4 harts (`-smp 4`) with `tp` (`x4`) Per-CPU state, strict 7-rank lock ordering, IRQ-save ticket spinlocks, SBI IPIs, and guard-paged kernel thread stacks.
- **Pragmatic Wheel Reuse**: Pins proven freestanding dependencies in `build.zig.zon` — **Limine** (`v11.2.1-binary`) for multi-arch UEFI boot, **Flanterm** (`v3.0.2`) for ANSI framebuffer rendering, and **dtc/libfdt** (`v1.8.1`) for Device Tree parsing — plus a pure-Zig GPT+FAT32 UEFI disk image builder (`tools/mkimage.zig`) requiring zero external imaging tools.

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

# 3. Build kernel ELF + 64 MiB GPT/FAT32 UEFI boot image
zig build

# 4. Run headless 4-hart SMP kernel integration self-test in QEMU
zig build test-qemu

# 5. Launch interactive QEMU (Flanterm graphical display + serial stdio)
zig build run
```

> **Note on Firmware Paths**: `tools/qemu_runner.zig` automatically searches standard Windows (`C:\Program Files\qemu\share\`) and Linux (`/usr/share/qemu-efi-riscv64/`, `/usr/share/qemu/`) EDK2 paths. Override with `-Dfw-code=<path>` and `-Dfw-vars=<path>` if installed elsewhere.

## Documentation

All engineering specifications are maintained in English:

- [AGENTS.md](AGENTS.md) — Contributor & AI agent engineering handbook
- [docs/architecture.md](docs/architecture.md) — Layered hybrid kernel architecture & roadmap
- [docs/boot-and-hal.md](docs/boot-and-hal.md) — Limine handoff, `BootInfo` contract & multi-arch porting guide
- [docs/memory-management.md](docs/memory-management.md) — HHDM, Buddy PMM, Slab heap & VMAR/VMO design
- [docs/concurrency-and-smp.md](docs/concurrency-and-smp.md) — Per-CPU state, 7-rank lock hierarchy & SMP scheduler
- [docs/object-and-ipc.md](docs/object-and-ipc.md) — Reference-counted objects, capability handles & Channel IPC
- [docs/coding-style-and-git.md](docs/coding-style-and-git.md) — Zig style conventions, comments & Git branching workflow

## License

Licensed under the [MIT License](LICENSE).
