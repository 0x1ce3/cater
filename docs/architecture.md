# Cater Kernel Architecture Specification

## 1. Design Philosophy

Cater is engineered as a long-lived **64-bit, multi-architecture Hybrid Operating System Kernel**. The primary anti-goal is "accidental monolithic coupling": hardcoding architecture registers, board MMIO addresses, or single-core globals into core subsystems.

Four foundational invariants govern every module in the tree:

1. **Strict Layering**: Every source directory belongs to one of five architectural layers (`L0`–`L4`). Imports may only point downward (`L(n) -> L(k)` where `k <= n`), with upward interaction restricted to VTables, callbacks, or trap dispatch hooks.
2. **Object & Capability Uniformity**: Kernel resources (`Thread`, `VmObject`, `VmAddressRegion`, `Channel`, and future `Process`, `Port`, `FileObject`) share an intrusive `ob.ObjectHeader` (reference counting, globally unique `koid`, runtime type tag, destroy VTable) and are accessed across privilege boundaries via generation-tagged capability handles (`ob.HandleTable`).
3. **64-Bit Higher-Half + HHDM**: All targets are 64-bit MMU platforms (`riscv64`, planned `x86_64`, `aarch64`, `loongarch64`). Physical RAM is linearly mapped into the Higher-Half Direct Map (HHDM), eliminating 32-bit `HIGHMEM` temporary mapping complexity.
4. **Day-1 SMP**: Per-CPU contexts (`ke.PerCpu`), lock-rank discipline (`ke.sync.lock_order`), atomic refcounting, and cross-CPU IPIs are built into the foundation rather than retrofitted later.

## 2. Layered System Topology

```text
+-------------------------------------------------------------------------+
| Layer 4: ABI Personalities (src/personalities/)                         |
|   - cater_native (Object / Handle / Channel syscalls)                   |
|   - posix_linux  (Planned Linux/POSIX compatibility personality)        |
+-------------------------------------------------------------------------+
| Layer 3: Executive Subsystems & Runtime Drivers (src/subsystems,drivers)|
|   - Device Discovery Bus (FDT via libfdt; ACPI planned via uACPI)       |
|   - Core Drivers (NS16550A UART, PLIC, Flanterm FB, SiFive Test)        |
|   - Executive Subsystem Host Contracts (Planned VFS, VirtIO Block/Net)  |
+-------------------------------------------------------------------------+
| Layer 2: Hybrid Object, Memory & IPC Core (src/ob, src/mm, src/ipc)     |
|   - ob:  ObjectHeader, Rights bitmask, generation-tagged HandleTable    |
|   - mm:  Typed Addr, PageFrame DB + Buddy PMM, Slab Heap, VMO & VMAR    |
|   - ipc: Paired bidirectional Channel (payload bytes + Handle transfer) |
+-------------------------------------------------------------------------+
| Layer 1: Microkernel Core (src/ke/)                                     |
|   - percpu: Per-CPU control block bound to arch register (tp on RV64)   |
|   - sync:   Lock ranks, IrqSpinLock, TicketLock, WaitQueue, Mutex       |
|   - sched:  Per-CPU preemptive thread scheduler + guard-paged stacks    |
|   - time:   Monotonic clock & periodic preemption ticks                 |
|   - diag:   Dual-sink structured logger & FP/ELF symbol panic unwinder  |
+-------------------------------------------------------------------------+
| Layer 0: Boot & Dual-Layer HAL (src/boot/, src/hal/)                    |
|   - boot: Limine protocol adapter -> bootloader-neutral BootInfo        |
|   - hal:  Comptime-verified CPU/ISA trait boundary (arch/riscv64/...)   |
+-------------------------------------------------------------------------+
```

## 3. Why a Hybrid Kernel?

A pure microkernel forces early bring-up to solve userspace ELF loading, IPC driver marshaling, and initrd bootstrapping before basic storage or filesystems can even run. Conversely, a traditional monolithic kernel tends to accumulate tight cross-subsystem coupling where drivers mutate scheduler internals and filesystems bypass memory-object invariants.

Cater combines the strongest properties of both:

- **Microkernel Base (`L0`–`L2`)**: Everything is a capability-controlled `ObjectHeader` entity. Virtual memory is expressed through `VmObject` and `VmAddressRegion`, and asynchronous/synchronous messaging flows through `Channel` endpoints capable of transferring capability handles with monotonically attenuated rights.
- **Modular In-Kernel Executive (`L3`)**: Performance-critical subsystems (VFS page cache, VirtIO block/network drivers, interrupt controllers) register through `src/subsystems/mod.zig` and consume the exact same `VmObject`/`Channel`/`HandleTable` primitives that future userspace servers will use. Drivers can be migrated between kernel-space and userspace without rewriting core contracts.
- **Pluggable ABI Personalities (`L4`)**: `src/personalities/mod.zig` isolates syscall numbering and argument marshaling from kernel internals, enabling both a clean native Cater Object ABI and a future POSIX/Linux RISC-V syscall compatibility layer (allowing reuse of `musl` and BusyBox userspace binaries).

## 4. Phased Roadmap

### Phase 1 — Hybrid Kernel Core Foundation (Current Scope)
- **M1**: Repository hygiene, formatting & CI gates, pinned dependencies (`limine`, `flanterm`, `dtc`), pure-Zig GPT+FAT32 UEFI image generator, and complete engineering docs.
- **M2**: Limine `riscv64` higher-half boot adapter -> `BootInfo`, dual-sink logging (Serial + Flanterm framebuffer), and `FullPanic` frame-pointer unwinder with `std.elf` `.symtab` symbol resolution.
- **M3**: Comptime Dual-Layer HAL, `riscv64` CSRs & SBI v2.0, freestanding `libfdt` wrapper, runtime discovery of NS16550A/PLIC/SiFive-Test, S-mode trap vector, and 100 Hz SBI timer ticks.
- **M4**: Typed `PhysAddr`/`VirtAddr`, `PageFrame` database + intrusive Buddy PMM, Slab kernel heap (`std.mem.Allocator`), `riscv64` Sv48/Sv39 page table switcher with strict W^X kernel remapping, and `VmObject`/`VmAddressRegion`.
- **M5**: 4-hart SMP wake-up via Limine MP, Per-CPU `tp` (`x4`) binding, SBI IPIs, 7-rank lock primitives (`IrqSpinLock`, `WaitQueue`, `Mutex`), guard-paged kernel threads, and per-CPU preemptive scheduler.
- **M6**: `ObjectHeader`, `Rights`, generation-tagged `HandleTable`, bidirectional `Channel` IPC with handle transfer, executive/personality boundary stubs, and automated 4-hart SMP QEMU integration self-tests.

### Phase 2 — Userspace, Executive VFS & POSIX Personality (Planned)
- `Process` kernel object owning an isolated user `AddressSpace` (`VmAddressRegion`) and `HandleTable`.
- ELF64 loader + Initrd (`tar`/`cpio`) + VFS executive subsystem.
- U-mode (`sstatus.SPP = 0`) transition, `ecall` trap dispatch into `personalities/native` and `personalities/posix`.
- VirtIO-MMIO / VirtIO-PCI block and console drivers.

### Phase 3 — Multi-Architecture Expansion (Planned)
- Implement `src/hal/arch/x86_64/` (4/5-level paging, IDT/GDT/APIC, `GS_BASE` Per-CPU, `uACPI`) and `src/hal/arch/aarch64/` (VMSAv8-64, GICv3, `TPIDR_EL1` Per-CPU) reusing the exact same Limine `BootInfo` contract and unmodified `L1`–`L4` kernel core.
