# Boot Handoff & Dual-Layer HAL Specification

## 1. Boot Isolation Strategy

Bootloaders vary across architectures and deployment targets (UEFI + Limine on workstations/VMs, U-Boot + OpenSBI on embedded RISC-V boards). To avoid coupling kernel internals to any single boot protocol, Cater enforces a strict translation boundary at entry:

```text
[EDK2 UEFI] -> [Limine BOOTRISCV64.EFI] -> [src/boot/limine.zig]
                                                   |
                                      translates requests once
                                                   v
                                        [boot.BootInfo (neutral)]
                                                   |
                                                   v
                                         [src/main.zig: kernelMain]
```

No file outside `src/boot/limine.zig` may import Limine structures or magic numbers. Supporting a direct OpenSBI/U-Boot boot stub in the future only requires adding a new `src/boot/opensbi.zig` adapter that populates the exact same `boot.BootInfo` structure.

### `BootInfo` Contract (`src/boot/boot_info.zig`)
- `arch_bsp_id: u64`: Hardware identifier of the bootstrap processor (RISC-V `mhartid`, x86 APIC ID, ARM MPIDR).
- `hhdm_offset: u64`: Base virtual address of the Higher-Half Direct Map.
- `paging_levels: u8`: Negotiated page-table depth (`3` for Sv39, `4` for Sv48 / x86_64 4-level).
- `kernel_phys_base` / `kernel_virt_base`: Physical and virtual load base of the kernel ELF.
- `kernel_elf_bytes: ?[]const u8`: Unstripped ELF image provided by Limine's `ExecutableFileRequest` for in-kernel `.symtab` panic symbolization.
- `dtb_phys: ?PhysAddr` and `rsdp_phys: ?PhysAddr`: Supports both DeviceTree and ACPI platforms natively.
- `framebuffer: ?FramebufferInfo`: Linear graphics framebuffer geometry and RGB bit masks for Flanterm.
- `memory_map: []const MemoryRegion`: Normalized physical memory ranges.
- `cpu_descriptors: []const BootCpuDescriptor`: SMP bootstrap descriptors for waking secondary CPUs.

## 2. Dual-Layer Hardware Abstraction Layer (HAL)

Cater separates **CPU/ISA differences** from **Platform/Board peripheral differences**:

### Layer 0A: Compile-Time Static CPU Contract (`src/hal/`)
A compiled kernel binary targets exactly one CPU architecture. Using runtime VTables for CSR reads, interrupt masking, or page table walks adds needless overhead and breaks inlining. Instead, `src/hal/hal.zig` selects `src/hal/arch/<arch>/mod.zig` statically via `build_options.arch` and verifies its complete signature surface at **compile time** (`verifyArchContract`):

| Namespace | Required Responsibilities |
| :--- | :--- |
| `Cpu` | `halt()`, `pause()`, `irqEnabled()`, `disableIrq()`, `enableIrq()`, `saveAndDisableIrq()`, `restoreIrq()`, `memoryBarrier()` |
| `PerCpu` | `getPointer()`, `setPointer(ptr)` (`tp` / `x4` on `riscv64`, `GS_BASE` on `x86_64`, `TPIDR_EL1` on `aarch64`) |
| `Trap` | `init()`, `TrapFrame` layout, arch-neutral `TrapCause` classification, external/timer/IPI dispatch hooks |
| `Mmu` | `PageTableRoot`, `createRoot()`, `map()`, `unmap()`, `protect()`, `translate()`, `activate()`, `flushLocal()`, `flushRemote()` |
| `Context` | `CpuContext`, `initKernelThread()`, `switchContext(prev, next)` |
| `Smp` | `sendIpi(cpu_mask)`, `broadcastStopIpi()`, `startSecondaryCpu(desc, ctx)` |
| `Time` | `readCounter()`, `scheduleNextTick(delta_ticks)` |
| `Console` | Early emergency `writeByte(u8)` before FDT/MMIO serial initializes (SBI DBCN / legacy console on `riscv64`) |

### Layer 0B: Runtime Peripheral Driver Model (`src/drivers/`)
Board hardware varies dynamically across QEMU configurations and real SoCs within the same ISA. Platform devices are therefore **never** placed in `src/hal/arch/`:
- `src/drivers/bus/fdt.zig` wraps official `dtc/libfdt` cleanly (using a minimal freestanding `libfdt_env.h` shim) and discovers devices by `compatible` string.
- The `SerialSink` and `IrqController` VTables isolate drivers from the kernel core. The RISC-V HAL exposes [supervisor interrupt file operations](../../src/hal/arch/riscv64/imsic.zig) for AIA systems. Controller discovery and [routing](../subsystems/drivers.md#interrupt-routing) belong to the drivers. The boot CPU initializes its own context first and each secondary initializes its local context before enabling interrupts.

## 3. Porting Cater to a New 64-Bit Architecture

To add `x86_64`, `aarch64`, or `loongarch64`:
1. Add the enum variant in `build.zig` and select the corresponding Limine EFI binary (`BOOTX64.EFI`, `BOOTAA64.EFI`, `BOOTLOONGARCH64.EFI`) and linker script (`linker/<arch>.ld`).
2. Create `src/hal/arch/<arch>/mod.zig` implementing every namespace checked by `src/hal/hal.zig`.
3. Add platform drivers for that architecture's interrupt controller / serial (e.g., APIC + 16550 I/O port or GICv3 + PL011) and wire ACPI (`uACPI`) via `boot_info.rsdp_phys` if applicable.
4. No changes are needed in `src/ke/`, `src/mm/`, `src/ob/`, `src/ipc/`, `src/subsystems/`, or `src/personalities/`.
