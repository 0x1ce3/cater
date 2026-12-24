# Cater Kernel Architecture

## 1. Design Philosophy

Cater keeps architecture registers and board-specific addresses out of core subsystems. Each subsystem must work across multiple CPUs.

Four foundational invariants govern every module in the tree:

1. **Strict Layering**: Every source directory belongs to one of five architectural layers (`L0`–`L4`). Imports may only point downward (`L(n) -> L(k)` where `k <= n`), with upward interaction restricted to VTables, callbacks, or trap dispatch hooks.
2. **Object & Capability Uniformity**: Kernel resources (`Thread`, `Process`, `FileObject`, `VmObject`, `VmAddressRegion`, `Channel`, and future `Port`) share an intrusive `ob.ObjectHeader` (reference counting, globally unique `koid`, runtime type tag, destroy VTable) and are accessed across privilege boundaries via generation-tagged capability handles (`ob.HandleTable`).
3. **64-Bit Higher-Half + HHDM**: All targets are 64-bit MMU platforms (`riscv64`, `aarch64` and `x86_64`, with `loongarch64` planned). Physical RAM is linearly mapped into the Higher-Half Direct Map (HHDM), eliminating 32-bit `HIGHMEM` temporary mapping complexity.
4. **Day-1 SMP**: Per-CPU contexts (`ke.PerCpu`), lock-rank discipline (`ke.sync.lock_order`), atomic refcounting, and cross-CPU IPIs are built into the foundation rather than retrofitted later.

## 2. Layered System Topology

```text
+-------------------------------------------------------------------------+
| Userspace (apps, SDK and guest tests use the shared cater_abi module)   |
|   - /bin/init, sh, svc, ls, cat, cp, cmp, find, mmap, truncate, echo     |
|   - /bin/lspci, threads, fdcat, events, timeout, time, prlimit, ps      |
|   - /bin/taskset, nice, renice, chrt, tty, setsid, utest                 |
|   - /bin/ping, netinfo, netstat, nslookup, httpget                      |
|   - /bin/echod, muxd, tcp, udp, udpechod                                |
+-------------------------------------------------------------------------+
| Layer 4: Dual ABI Personalities (kernel/syscalls/)                    |
|   - posix_linux  (<  0xCA7E_0000: Linux target-specific syscalls)       |
|   - cater_native (>= 0xCA7E_0000: Capability / VMO / Channel / Spawn)   |
+-------------------------------------------------------------------------+
| Layer 3: Subsystems and drivers (kernel, kernel/drivers)           |
|   - proc: Process lifecycle, FdTable, W^X ELF64 loader, CoW fork/exec   |
|   - procfs: Process records, task directories and descriptor links      |
|   - vfs:  FileObject, tarfs, media, devfs, FatFs, ext, pipe             |
|   - net:  Ethernet, ARP, IPv4, ICMP, DHCP, UDP and TCP sockets          |
|   - drivers: FDT/ACPI, PLIC/AIA/GICv3/APIC, UART, Flanterm, VirtIO      |
+-------------------------------------------------------------------------+
| Layer 2: Object, Memory & IPC Core (kernel/objects, kernel/memory, kernel/ipc)            |
|   - ob:  ObjectHeader, Rights bitmask, generation-tagged HandleTable    |
|   - mm:  Typed Addr, Buddy PMM, Slab, VMO/VMAR, CoW AddressSpace,       |
|          privileged HHDM usercopy                                       |
|   - ipc: Paired bidirectional Channel (payload bytes + Handle transfer) |
+-------------------------------------------------------------------------+
| Layer 1: Microkernel Core (kernel/core/)                                     |
|   - percpu: Per-CPU control block bound to a dedicated CPU register     |
|   - sync:   Lock ranks, IrqSpinLock, WaitQueue, Mutex                   |
|   - sched:  Per-CPU weighted scheduling, root switch, SMP safe reaping  |
|   - time:   Monotonic clock & periodic preemption ticks                 |
|   - diag:   Dual-sink structured logger & FP/ELF symbol panic unwinder  |
+-------------------------------------------------------------------------+
| Layer 0: Shared ABI, Boot & Dual-Layer HAL (abi, kernel/boot, kernel/hal) |
|   - abi:  Shared kernel <-> user POSIX & Cater Native wire definitions  |
|   - boot: Limine v11 adapter -> BootInfo (memmap, MP, modules, cmdline) |
|   - hal:  Comptime-verified CPU/ISA contract (arch/<arch>/... )         |
+-------------------------------------------------------------------------+
```

## 3. Subsystem boundaries

Cater separates kernel mechanisms, services and system call interfaces.

- **Core (L0–L2)** provides scheduling, memory, objects, handles and channels.
- **Subsystems (L3)** implement file and process operations. Drivers discover hardware through the device tree or ACPI.
- **System calls (L4)** translate Linux and Cater ABI requests into operations on these shared resources.

[Kernel startup](../../kernel/main.zig) supplies the scheduler with a [read-only service table](../../kernel/core/sched/resources.zig) containing the allocator, kernel root, guarded stack operations and secondary CPU initialization. The VMAR holds the stack VMO until the owning thread is off its CPU. The logger receives a device callback. The HAL reports unexpected interrupts through a trap hook and passes fatal register dumps to the emergency panic handler.

The [host layer test](../../tools/checks/layers.zig) scans Zig source tokens on every `zig build test`. It checks relative imports against this graph, keeps user modules separate and rejects direct `builtin.cpu.arch` switches in architecture-independent kernel code. The test runs with the repository root as its working directory. Kernel startup and host test roots assemble multiple layers.

## 4. Roadmap

See the [Cater Kernel roadmap](../roadmap.md) for completed milestones, available features, verification status and planned work.
