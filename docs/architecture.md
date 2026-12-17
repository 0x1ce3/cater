# Cater Kernel Architecture Specification

## 1. Design Philosophy

Cater is engineered as a long-lived **64-bit, multi-architecture Hybrid Operating System Kernel**. The primary anti-goal is "accidental monolithic coupling": hardcoding architecture registers, board MMIO addresses, or single-core globals into core subsystems.

Four foundational invariants govern every module in the tree:

1. **Strict Layering**: Every source directory belongs to one of five architectural layers (`L0`–`L4`). Imports may only point downward (`L(n) -> L(k)` where `k <= n`), with upward interaction restricted to VTables, callbacks, or trap dispatch hooks.
2. **Object & Capability Uniformity**: Kernel resources (`Thread`, `Process`, `FileObject`, `VmObject`, `VmAddressRegion`, `Channel`, and future `Port`) share an intrusive `ob.ObjectHeader` (reference counting, globally unique `koid`, runtime type tag, destroy VTable) and are accessed across privilege boundaries via generation-tagged capability handles (`ob.HandleTable`).
3. **64-Bit Higher-Half + HHDM**: All targets are 64-bit MMU platforms (`riscv64`, planned `x86_64`, `aarch64`, `loongarch64`). Physical RAM is linearly mapped into the Higher-Half Direct Map (HHDM), eliminating 32-bit `HIGHMEM` temporary mapping complexity.
4. **Day-1 SMP**: Per-CPU contexts (`ke.PerCpu`), lock-rank discipline (`ke.sync.lock_order`), atomic refcounting, and cross-CPU IPIs are built into the foundation rather than retrofitted later.

## 2. Layered System Topology

```text
+-------------------------------------------------------------------------+
| Userspace (user/apps/*, user/lib/* -> imports ONLY src/abi/ cater_abi)  |
|   - PID 1 /bin/init, interactive /bin/sh, /bin/{ls,cat,echo,utest}      |
+-------------------------------------------------------------------------+
| Layer 4: Dual ABI Personalities (src/personalities/)                    |
|   - posix_linux  (<  0xCA7E_0000: Linux riscv64 asm-generic syscalls)   |
|   - cater_native (>= 0xCA7E_0000: Capability / VMO / Channel / Spawn)   |
+-------------------------------------------------------------------------+
| Layer 3: Executive Subsystems & Runtime Drivers (src/subsystems,drivers)|
|   - proc: Process lifecycle, FdTable, W^X ELF64 loader, CoW fork/exec   |
|   - vfs:  FileObject (ObjectHeader), tarfs, ramfs, devfs, pipe, mount   |
|   - drivers: FDT (libfdt), PLIC + IRQ-driven NS16550A, Flanterm, SiFive |
+-------------------------------------------------------------------------+
| Layer 2: Hybrid Object, Memory & IPC Core (src/ob, src/mm, src/ipc)     |
|   - ob:  ObjectHeader, Rights bitmask, generation-tagged HandleTable    |
|   - mm:  Typed Addr, Buddy PMM, Slab, VMO/VMAR, CoW AddressSpace,       |
|          permanent SUM=0 HHDM usercopy                                  |
|   - ipc: Paired bidirectional Channel (payload bytes + Handle transfer) |
+-------------------------------------------------------------------------+
| Layer 1: Microkernel Core (src/ke/)                                     |
|   - percpu: Per-CPU control block bound to arch register (tp on RV64)   |
|   - sync:   Lock ranks, IrqSpinLock, WaitQueue, Mutex                   |
|   - sched:  Per-CPU preemptive scheduler, satp switch, SMP safe reaping |
|   - time:   Monotonic clock & periodic preemption ticks                 |
|   - diag:   Dual-sink structured logger & FP/ELF symbol panic unwinder  |
+-------------------------------------------------------------------------+
| Layer 0: Shared ABI, Boot & Dual-Layer HAL (src/abi, src/boot, src/hal) |
|   - abi:  Shared kernel <-> user POSIX & Cater Native wire definitions  |
|   - boot: Limine v11 adapter -> BootInfo (memmap, MP, modules, cmdline) |
|   - hal:  Comptime-verified CPU/ISA contract (arch/riscv64/...)         |
+-------------------------------------------------------------------------+
```

## 3. Why a Hybrid Kernel?

A pure microkernel forces early bring-up to solve userspace ELF loading, IPC driver marshaling, and initrd bootstrapping before basic storage or filesystems can even run. Conversely, a traditional monolithic kernel tends to accumulate tight cross-subsystem coupling where drivers mutate scheduler internals and filesystems bypass memory-object invariants.

Cater combines the strongest properties of both:

- **Microkernel Base (`L0`–`L2`)**: Everything is a capability-controlled `ObjectHeader` entity. Virtual memory is expressed through `VmObject` and `VmAddressRegion`, and asynchronous/synchronous messaging flows through `Channel` endpoints capable of transferring capability handles with monotonically attenuated rights.
- **Modular In-Kernel Executive (`L3`)**: Performance-critical subsystems (VFS page cache, VirtIO block/network drivers, interrupt controllers) register through `src/subsystems/mod.zig` and consume the exact same `VmObject`/`Channel`/`HandleTable` primitives that future userspace servers will use. Drivers can be migrated between kernel-space and userspace without rewriting core contracts.
- **Pluggable ABI Personalities (`L4`)**: `src/personalities/mod.zig` isolates syscall numbering and argument marshaling from kernel internals, enabling both a clean native Cater Object ABI and a future POSIX/Linux RISC-V syscall compatibility layer (allowing reuse of `musl` and BusyBox userspace binaries).

## 4. Phased Roadmap

### Phase 1 — Hybrid Kernel Core Foundation (Completed — M1–M6)
- **M1**: Repository hygiene, formatting & CI gates, pinned dependencies (`limine`, `flanterm`, `dtc`), pure-Zig GPT+FAT32 UEFI image generator, and complete engineering docs.
- **M2**: Limine `riscv64` higher-half boot adapter -> `BootInfo`, dual-sink logging (Serial + Flanterm framebuffer), and `FullPanic` frame-pointer unwinder with `std.elf` `.symtab` symbol resolution.
- **M3**: Comptime Dual-Layer HAL, `riscv64` CSRs & SBI v2.0, freestanding `libfdt` wrapper, runtime discovery of NS16550A/PLIC/SiFive-Test, S-mode trap vector, and 100 Hz SBI timer ticks.
- **M4**: Typed `PhysAddr`/`VirtAddr`, `PageFrame` database + intrusive Buddy PMM, Slab kernel heap (`std.mem.Allocator`), `riscv64` Sv48/Sv39 page table switcher with strict W^X kernel remapping, and `VmObject`/`VmAddressRegion`.
- **M5**: 4-hart SMP wake-up via Limine MP, Per-CPU `tp` (`x4`) binding, SBI IPIs, 7-rank lock primitives (`IrqSpinLock`, `WaitQueue`, `Mutex`), guard-paged kernel threads, and per-CPU preemptive scheduler.
- **M6**: `ObjectHeader`, `Rights`, generation-tagged `HandleTable`, bidirectional `Channel` IPC with handle transfer, executive/personality boundary stubs, and automated 4-hart SMP QEMU integration self-tests.

### Phase 2 — Userspace, Hybrid VFS & Dual Personalities (Completed — M7–M12)
- **M7**: Shared `src/abi/` (`cater_abi`), kernel-stack-top `288(sp)` `tp` reload & `SIE` masking in `trap_entry.S`, per-process Sv48/Sv39 user page-table roots, CoW `mm/address_space.zig`, and permanent `SUM=0` HHDM `mm/usercopy.zig`.
- **M8**: Pure-Zig USTAR Initrd builder (`tools/mktar.zig`), Limine `LimineModuleRequest`, PLIC IRQ 10 + NS16550A RX interrupt console ring, and Hybrid VFS (`FileObject` + `tarfs`/`ramfs`/`devfs`/`pipe`).
- **M9**: `subsystems/proc/` (`FdTable`, W^X ELF64 loader + Linux psABI stack, `Process` lifecycle, CoW `forkCow`, `execveFromVfs`, `wait4`, SMP `on_cpu` safe reaping, and U-mode fault containment).
- **M10**: Dual coexisting syscall personalities (`posix_linux` upstream `riscv64` syscalls + `cater_native` `0xCA7E_0000+` capability/VMO/Channel/spawn syscalls).
- **M11**: Standalone `user/` SDK (`user/linker.ld`, `crt0.S`, `entry.zig`, `posix`/`native`/`io`), PID 1 `/bin/init`, interactive `/bin/sh` with pipelines & `sysinfo`, `/bin/{ls,cat,echo}`, and automated 7-suite U-mode `/bin/utest`.
- **M12**: Phase 2 engineering specifications (`docs/userspace-and-syscalls.md`, `docs/vfs-and-drivers.md`) and full documentation sync.

### Phase 3 — Storage, Networking & Multi-Architecture Expansion (Planned)
- VirtIO-MMIO / VirtIO-PCI block & network drivers, persistent filesystem (EXT2/FAT32), and userland `musl`/BusyBox bring-up.
- Implement `src/hal/arch/x86_64/` (4/5-level paging, IDT/GDT/APIC, `GS_BASE` Per-CPU, `uACPI`) and `src/hal/arch/aarch64/` (VMSAv8-64, GICv3, `TPIDR_EL1` Per-CPU) reusing the exact same Limine `BootInfo` contract and unmodified `L1`–`L4` kernel core.
