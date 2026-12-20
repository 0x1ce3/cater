# Cater Kernel Architecture

## 1. Design Philosophy

Cater keeps architecture registers and board-specific addresses out of core subsystems. Each subsystem must work across multiple CPUs.

Four foundational invariants govern every module in the tree:

1. **Strict Layering**: Every source directory belongs to one of five architectural layers (`L0`–`L4`). Imports may only point downward (`L(n) -> L(k)` where `k <= n`), with upward interaction restricted to VTables, callbacks, or trap dispatch hooks.
2. **Object & Capability Uniformity**: Kernel resources (`Thread`, `Process`, `FileObject`, `VmObject`, `VmAddressRegion`, `Channel`, and future `Port`) share an intrusive `ob.ObjectHeader` (reference counting, globally unique `koid`, runtime type tag, destroy VTable) and are accessed across privilege boundaries via generation-tagged capability handles (`ob.HandleTable`).
3. **64-Bit Higher-Half + HHDM**: All targets are 64-bit MMU platforms (`riscv64`, planned `x86_64`, `aarch64`, `loongarch64`). Physical RAM is linearly mapped into the Higher-Half Direct Map (HHDM), eliminating 32-bit `HIGHMEM` temporary mapping complexity.
4. **Day-1 SMP**: Per-CPU contexts (`ke.PerCpu`), lock-rank discipline (`ke.sync.lock_order`), atomic refcounting, and cross-CPU IPIs are built into the foundation rather than retrofitted later.

## 2. Layered System Topology

```text
+-------------------------------------------------------------------------+
| Userspace (user/apps/*, user/lib/* -> imports ONLY src/abi/ cater_abi)  |
|   - /bin/init, sh, ls, cat, echo, ping, netinfo, lspci, utest           |
+-------------------------------------------------------------------------+
| Layer 4: Dual ABI Personalities (src/personalities/)                    |
|   - posix_linux  (<  0xCA7E_0000: Linux riscv64 asm-generic syscalls)   |
|   - cater_native (>= 0xCA7E_0000: Capability / VMO / Channel / Spawn)   |
+-------------------------------------------------------------------------+
| Layer 3: Subsystems and drivers (src/subsystems, src/drivers)           |
|   - proc: Process lifecycle, FdTable, W^X ELF64 loader, CoW fork/exec   |
|   - vfs:  FileObject, tarfs, ramfs, devfs, FAT32, pipe, mount           |
|   - net:  Ethernet, ARP, IPv4, ICMP echo                                |
|   - drivers: FDT, PLIC, NS16550A, Flanterm, SiFive, VirtIO-MMIO/PCI     |
+-------------------------------------------------------------------------+
| Layer 2: Object, Memory & IPC Core (src/ob, src/mm, src/ipc)            |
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

## 3. Subsystem boundaries

Cater separates kernel mechanisms, services and system call interfaces.

- **Core (L0–L2)** provides scheduling, memory, objects, handles and channels.
- **Subsystems (L3)** implement file and process operations. Drivers discover hardware through the device tree.
- **System calls (L4)** translate Linux and Cater ABI requests into operations on these shared resources.

## 4. Phased Roadmap

### Phase 1 — Kernel Core Foundation (Completed — M1–M6)
- **M1**: Repository hygiene, formatting & CI gates, pinned dependencies (`limine`, `flanterm`, `dtc`), pure-Zig GPT+FAT32 UEFI image generator, and complete engineering docs.
- **M2**: Limine `riscv64` higher-half boot adapter -> `BootInfo`, dual-sink logging (Serial + Flanterm framebuffer), and `FullPanic` frame-pointer unwinder with `std.elf` `.symtab` symbol resolution.
- **M3**: Comptime Dual-Layer HAL, `riscv64` CSRs & SBI v2.0, freestanding `libfdt` wrapper, runtime discovery of NS16550A/PLIC/SiFive-Test, S-mode trap vector, and 100 Hz SBI timer ticks.
- **M4**: Typed `PhysAddr`/`VirtAddr`, `PageFrame` database + intrusive Buddy PMM, Slab kernel heap (`std.mem.Allocator`), `riscv64` Sv48/Sv39 page table switcher with strict W^X kernel remapping, and `VmObject`/`VmAddressRegion`.
- **M5**: 4-hart SMP wake-up via Limine MP, Per-CPU `tp` (`x4`) binding, SBI IPIs, 7-rank lock primitives (`IrqSpinLock`, `WaitQueue`, `Mutex`), guard-paged kernel threads, and per-CPU preemptive scheduler.
- **M6**: `ObjectHeader`, `Rights`, generation-tagged `HandleTable`, bidirectional `Channel` IPC with handle transfer, executive/personality boundary stubs, and automated 4-hart SMP QEMU integration self-tests.

### Phase 2 — Userspace, VFS & Dual Personalities (Completed — M7–M12)
- **M7**: Shared `src/abi/` (`cater_abi`), kernel-stack-top `288(sp)` `tp` reload & `SIE` masking in `trap_entry.S`, per-process Sv48/Sv39 user page-table roots, CoW `mm/address_space.zig`, and permanent `SUM=0` HHDM `mm/usercopy.zig`.
- **M8**: Pure-Zig USTAR Initrd builder (`tools/mktar.zig`), Limine `LimineModuleRequest`, PLIC IRQ 10 + NS16550A RX interrupt console ring, and VFS (`FileObject` + `tarfs`/`ramfs`/`devfs`/`pipe`).
- **M9**: `subsystems/proc/` (`FdTable`, W^X ELF64 loader + Linux psABI stack, `Process` lifecycle, CoW `forkCow`, `execveFromVfs`, `wait4`, SMP `on_cpu` safe reaping, and U-mode fault containment).
- **M10**: Dual coexisting syscall personalities (`posix_linux` upstream `riscv64` syscalls + `cater_native` `0xCA7E_0000+` capability/VMO/Channel/spawn syscalls).
- **M11**: Standalone `user/` SDK (`user/linker.ld`, `crt0.S`, `entry.zig`, `posix`/`native`/`io`), PID 1 `/bin/init`, interactive `/bin/sh` with pipelines & `sysinfo`, `/bin/{ls,cat,echo}`, and automated 7-suite U-mode `/bin/utest`.
- **M12**: Phase 2 engineering specifications (`docs/userspace-and-syscalls.md`, `docs/vfs-and-drivers.md`) and full documentation sync.

### Phase 3 — Storage, Networking and Architecture Ports (In progress)

- [x] **M13 — Persistent storage.** The kernel discovers VirtIO-MMIO block devices and mounts the writable FAT32 volume at `/data`. The shell supports `>`, `>>` and `rm`.
- [x] **M14 — Directories and long names.** FAT32 directories grow on demand. The shell supports `mkdir`, `rmdir` and quoted UTF-8 paths. The [storage tests](vfs-and-drivers.md#verification) verify nested paths and file contents across two boots.
- [x] **M15 — IPv4 networking.** The [VirtIO Ethernet driver](vfs-and-drivers.md#6-networking) supports MMIO v1 and v2. Cater resolves addresses with ARP and sends and answers ICMP echo requests. Use `netinfo` and `ping` in the shell.
- [x] **M16 — PCIe and VirtIO-PCI.** The kernel [enumerates PCI functions](vfs-and-drivers.md#7-pcie-and-virtio-pci), follows configured bridges and routes INTx through the PLIC. The block and network drivers share their queues across PCI and MMIO. Run `lspci` to inspect the detected devices.
- [ ] Extend filesystem support and bring up musl and BusyBox.
- [ ] Add x86_64 and aarch64 HAL implementations that reuse the Limine `BootInfo` contract and the shared kernel layers.
