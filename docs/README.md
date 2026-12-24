# Cater documentation

Start with [building and booting Cater](getting-started.md).
Read the [distribution instructions](../DISTRIBUTION.md) before releasing binaries.
The [capability matrix](capabilities.md) pairs example commands with known limits.

## Using the guest

| Task | Guide |
| --- | --- |
| Launch musl, glibc or BusyBox programs | [Linux programs and threads](guides/linux.md) |
| Pin a task, inspect priorities or cap resources | [Scheduling and process control](guides/processes.md) |
| Inspect system activity and process records | [Clocks and monitoring](guides/monitoring.md) |
| Start a service at boot, restart or stop it | [System services](guides/services.md) |
| Manage shell jobs or replay a session | [Terminal sessions](guides/terminal.md) |
| Inspect PCI devices and interrupt delivery | [Hardware](guides/hardware.md) |
| Test a route, start a server or pass an open file | [Networking and sockets](guides/networking.md) |
| Transfer data, lock files or follow a log | [Files, pipes and logs](guides/io.md) |
| Save data across boots or check a volume | [Persistent storage](guides/storage.md) |

## Kernel design

Read the [architecture overview](architecture/overview.md) first. The design notes describe how the layers interact.

- [Boot and hardware abstraction](architecture/boot-and-hal.md)
- [Concurrency, locking and scheduling](architecture/concurrency-and-smp.md)
- [Memory management](architecture/memory-management.md)
- [Objects, handles and IPC](architecture/object-and-ipc.md)
- [Filesystems and disk recovery](subsystems/filesystem.md)
- [Interrupts, PCI and VirtIO](subsystems/drivers.md)
- [Ethernet and network protocols](subsystems/networking.md)

## Userspace and ABI

- [Memory isolation, ELF loading and dynamic linking](userspace/overview.md)
- [Linux syscall reference](userspace/linux-abi.md) and [native capabilities](userspace/native-abi.md)
- [Threads, processes, signals and limits](userspace/processes.md)
- [Terminal control](userspace/terminal.md)
- [Files, polling and event descriptors](userspace/files.md)
- [Local, IPv4 and IPv6 sockets](userspace/sockets.md)
- [SDK entry point](../userspace/sdk/cater.zig) and [shared ABI](../abi/mod.zig)

## Development

See [contributing](../CONTRIBUTING.md), [Zig style](development/coding-style.md),
[test commands](development/testing.md), [coverage](development/coverage.md) and
[continuous integration](development/ci.md).

See [local state](development/local-state.md) for persistent disks, serial logs
and verified board images under `.cater/`.

See the [board guides](../boards/README.md) for supported hardware,
image packaging and the shared serial console.

The [roadmap](roadmap.md) tracks current work and links to the
[milestone archive](history/milestones.md) and historical verification notes.
