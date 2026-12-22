# Boot Handoff & Dual-Layer HAL Specification

## 1. Boot Isolation Strategy

Bootloaders vary across architectures and deployment targets (UEFI + Limine on workstations/VMs, U-Boot + OpenSBI on embedded RISC-V boards). To avoid coupling kernel internals to any single boot protocol, Cater enforces a strict translation boundary at entry:

```text
[EDK2 UEFI] -> [Limine EFI application] -> [src/boot/limine.zig]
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
- `paging_levels: u8`: Negotiated page-table depth (`3` for Sv39, `4` for Sv48 or Arm 4 KiB translation).
- `kernel_phys_base` / `kernel_virt_base`: Physical and virtual load base of the kernel ELF.
- `kernel_elf_bytes: ?[]const u8`: Unstripped ELF image provided by Limine's `ExecutableFileRequest` for in-kernel `.symtab` panic symbolization.
- `dtb_phys: ?PhysAddr` and `rsdp_phys: ?PhysAddr`: Firmware discovery pointers. Both current platforms use the device tree.
- `firmware_clock: ?FirmwareClock` carries validated runtime ranges and a clock callback only when the adapter supports a physical EFI call.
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
| `Mmu` | `PageTableRoot`, `createRoot()`, `map()`, `unmap()`, `protect()`, `translate()`, `activate()`, `flushLocal()`, `flushShared()` |
| `Context` | `caller()`, `initKernelStack()`, `switchContext(prev, next)` |
| `Smp` | `sendIpi(arch_id)`, `startSecondaryCpu(desc, ctx)` |
| `Time` | `frequency()`, `readCounter()`, `setNextEvent(deadline)` |
| `Console` | Early emergency `writeByte(u8)` before FDT/MMIO serial initializes (SBI DBCN / legacy console on `riscv64`) |

### Layer 3: Runtime Peripheral Driver Model (`src/drivers/`)
Board hardware varies dynamically across QEMU configurations and real SoCs within the same ISA. Platform devices are therefore **never** placed in `src/hal/arch/`:
- `src/drivers/bus/fdt.zig` wraps official `dtc/libfdt` cleanly (using a minimal freestanding `libfdt_env.h` shim) and discovers devices by `compatible` string.
- The `SerialSink` and `IrqController` VTables isolate drivers from the kernel core. The RISC-V HAL exposes [supervisor interrupt file operations](../../src/hal/arch/riscv64/imsic.zig) for AIA systems. Controller discovery and [routing](../subsystems/drivers.md#interrupt-routing) belong to the drivers. The boot CPU initializes its own context first and each secondary initializes its local context before enabling interrupts.

### Boot targets

The build passes a single guest selection to the kernel, ABI, SDK, Linux
fixtures, archive packer and runner. Each image has its own Limine executable
and uses [the same higher-half layout](../../linker/kernel.ld). The
[boot adapter](../../src/boot/limine.zig) owns the MP descriptor offsets and
publishes the startup argument before the secondary entry point. The kernel
sees only CPU descriptors, typed addresses and a boot context.

| Property | RISC-V 64 | AArch64 |
| --- | --- | --- |
| EFI entry | `BOOTRISCV64.EFI`, Limine base revision 3 | `BOOTAA64.EFI`, base revision 6 |
| CPU | S-mode, kernel built without F/D/V | EL1 with PAN, general-purpose registers only in kernel code |
| User entry | `sret` to U-mode | `eret` to EL0t |
| Time and wakeups | Device-tree timebase, SBI timer and IPI | `CNTFRQ_EL0`, virtual counter and timer, GICv3 SGI |
| Shutdown | SiFive Test or SBI | PSCI SYSTEM_OFF over HVC |
| Console | Early SBI, then NS16550A | BSP buffers up to 8 KiB until PL011 is mapped |

When the Arm firmware reserves the RTC, the device tree can mark the PL031
disabled. Cater respects that status. The [EFI adapter](../../src/boot/efi.zig)
validates runtime descriptors and the GetTime entry before leaving the initial
mapping. The [clock driver](../../src/drivers/system/firmware_clock.zig)
installs a private supervisor-only identity mapping for those regions.
A sample switches the low translation root with IRQs masked, calls GetTime
under the RTC lock and restores the previous root. No process maps the
runtime regions. An enabled PL031 can be sampled directly. The boot timestamp
remains the fallback when no live clock is available.

## 3. Porting Cater to a New 64-Bit Architecture

For a further 64-bit port, such as x86_64 or LoongArch64, follow these steps.
1. Add the enum variant in `build.zig` and select the corresponding Limine EFI binary, compiler target and CPU entry files.
2. Create `src/hal/arch/<arch>/mod.zig` implementing every namespace checked by `src/hal/hal.zig`.
3. Add platform drivers for that architecture's interrupt controller / serial (e.g., APIC + 16550 I/O port or GICv3 + PL011) and wire ACPI (`uACPI`) via `boot_info.rsdp_phys` if applicable.
4. Supply a userspace startup object, Linux ABI definitions and pinned guest fixtures. Run the full device matrix with the shared test dispatch.
