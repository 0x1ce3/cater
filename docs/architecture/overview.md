# Cater architecture

## 1. System components

Cater boots on 64-bit RISC-V, Arm and x86. The [build graph](../../build.zig)
combines the [Cater Kernel](../../kernel/main.zig), a user archive and the
[Limine menu](../../config/limine.conf) on a GPT disk. The archive supplies
the [default files](../../config/rootfs/etc/), [PID 1](../../userspace/init/),
the [shell](../../userspace/shell/), commands, services and Linux runtimes.

[Public definitions](../../abi/mod.zig) are a separate Zig module,
`cater_abi`. The [Cater SDK](../../userspace/sdk/cater.zig) exposes them as
`cater.abi` and adds the `cater.posix` and `cater.native` wrappers. Linux
binaries use the [Linux ABI](../userspace/linux-abi.md) directly. The two
interfaces share process resources. The [Cater Native ABI](../userspace/native-abi.md)
uses call numbers at or above `0xCA7E_0000`.

## 2. Kernel layers

A kernel implementation may import its own layer and lower layers. Callbacks,
operation tables and trap hooks carry notifications in the other direction.
The high-level assembly code lives at the kernel entry point and in
[startup](../../kernel/startup/). The ABI is a leaf dependency available
to all layers.

| Layer | Directories under `kernel/` | Responsibility |
| --- | --- | --- |
| L0 | `lib`, `boot`, `hal` | Freestanding utilities, neutral boot records and CPU operations |
| L1 | `core` | Per-CPU state, synchronization, scheduling, time, logging and panic handling |
| L2 | `memory`, `objects`, `ipc` | Physical frames, heap, address spaces, reference counting, capability handles and channels |
| L3 | `drivers`, `fs`, `net`, `process`, `tty` | Discovered devices, filesystems, networking, process lifetime and terminals |
| L4 | `syscalls/linux`, `syscalls/native` | User memory validation, argument conversion and dispatch |

The kernel runs in the higher half. Physical RAM has a linear direct mapping.
Typed physical and virtual addresses distinguish the two views. Each user
process has a separate address space except during a bounded `vfork` handoff.
A generation-tagged handle names a reference-counted object with explicit
rights. See [SMP and lock ordering](concurrency-and-smp.md) for the scheduler
barrier, the seven lock ranks and cross-CPU lifetime rules.

## 3. Subsystem boundaries

- **Boot and CPU startup.** [Limine](../../kernel/boot/limine.zig) translates
  boot records and owns the release protocol. A [CPU descriptor](../../kernel/hal/cpu.zig)
  carries a start callback. The target HAL installs its registers, page table
  and stack before invoking the common secondary entry point.
- **Scheduling.** [Kernel startup](../../kernel/main.zig) installs a
  [read-only service table](../../kernel/core/sched/resources.zig). The
  scheduler can switch roots and retire guarded stacks without importing
  the memory manager. A thread must be off its CPU before its stack is freed.
- **Files.** [Mount assembly](../../kernel/startup/mounts.zig) connects the
  root archive, temporary volume, devices, procfs and discovered disks.
  It binds console and PTY operations to devfs and supplies typed snapshots
  to procfs. [Process inspection](../../kernel/process/inspect.zig) pins task
  resources and checks live identity. Procfs owns names and presentation.
  VFS operates on vnodes. [FileObject](../../kernel/fs/vfs/file_object.zig)
  owns cursor and final-close semantics. Weak observers synchronize with
  release at rank 3. Pipes implement the vnode offer operation. File events
  take node information without importing the open file implementation.
- **Processes and terminals.** The [process table](../../kernel/process/table.zig)
  owns task and session state. The terminal embeds its control record and
  [PID 1 startup](../../kernel/startup/userspace.zig) passes it to the loader.
  Session transitions share the process lifecycle lock.
- **Networking.** [Interface state](../../kernel/net/interface.zig) holds
  the published links, port tables and network mutex. [Address helpers](../../kernel/net/ip_address.zig)
  operate on snapshots. TCP stream operations and local socket owners supply
  transport-specific callbacks.
- **System calls.** [Argument copying](../../kernel/syscalls/exec_args.zig)
  takes bounded snapshots of user strings. Both dispatchers keep their own
  errors, numbering and return conventions. The [file descriptor table](../../kernel/process/fd_table.zig) validates full-width register values before either interface narrows an index.

## 4. Host tools and checks

[Offline disk tools](../../tools/disk/) provide their own device and allocator.
[Disk formats](../../kernel/disk_formats.zig) expose only codecs, on-disk
records and the block contract. Live mounts, scheduling, device discovery and
VM state stay outside the host build. Image builders, QEMU fixtures, source
checks and cache maintenance each have a separate owner in [tools](../../tools/).

Every `zig build test` runs an [uncached scanner](../../tools/checks/layers.zig)
from the project root. It tokenizes Zig imports in the build, ABI, kernel,
userspace and tools, normalizes relative paths and follows named modules.
It checks file cycles across all target alternatives and also groups kernel
files by owner to catch reverse dependencies through different files.
Concrete filesystems such as procfs are separate from the general VFS.
Neither syscall personality may import the other. The scanner checks
layer direction, the
offline disk dependency graph and the separation of applications and tests.
See [test profiles](../development/testing.md) and the [roadmap](../roadmap.md).
