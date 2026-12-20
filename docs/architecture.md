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
|   - /bin/init, sh, ls, cat, cp, cmp, find, mmap, truncate, echo         |
|   - /bin/lspci, utest                                                   |
|   - /bin/ping, netinfo, netstat, nslookup, httpget                      |
|   - /bin/echod, muxd, tcp, udp, udpechod                                |
+-------------------------------------------------------------------------+
| Layer 4: Dual ABI Personalities (src/personalities/)                    |
|   - posix_linux  (<  0xCA7E_0000: Linux riscv64 asm-generic syscalls)   |
|   - cater_native (>= 0xCA7E_0000: Capability / VMO / Channel / Spawn)   |
+-------------------------------------------------------------------------+
| Layer 3: Subsystems and drivers (src/subsystems, src/drivers)           |
|   - proc: Process lifecycle, FdTable, W^X ELF64 loader, CoW fork/exec   |
|   - vfs:  FileObject, tarfs, ramfs, devfs, FAT32, pipe, mount           |
|   - net:  Ethernet, ARP, IPv4, ICMP, DHCP, UDP and TCP sockets          |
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

## 4. Roadmap

See the [Cater Kernel roadmap](roadmap.md) for completed milestones, available features, verification status and planned work.
