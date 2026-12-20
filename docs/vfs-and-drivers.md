# Filesystems and devices

## 1. VFS objects

POSIX file descriptors and native handles can refer to the same open `FileObject`.

- **`Vnode` (`src/subsystems/vfs/vnode.zig`)**: Reference-counted filesystem node exposing a polymorphic `VnodeOps` VTable (`read`, `write`, `append`, `lookup`, `readdir`, `create`, `mkdir`, `unlink`, `truncate`, `stat`, `asVmo`, `destroy`).
- **`FileObject` (`src/subsystems/vfs/file_object.zig`)**: Embeds `ob.ObjectHeader` with `ObjectType.file`, carrying a retained `*Vnode`, open flags, and atomic stream/directory cursors (`offset`, `dir_cursor`). Because `FileObject` is a first-class kernel object:
  - When the filesystem supplies `asVmo`, it exports file contents as a `VmObject` (`FileObject.asVmo()`) used directly by both POSIX file-backed `mmap` and Cater Native `file_as_vmo`.
  - It can be placed into a process `HandleTable` and transferred across processes over `Channel` IPC with capability rights.
- **`FdTable` vs `HandleTable`**:
  - `FdTable` (`src/subsystems/proc/fd_table.zig`, Rank-3 lock, 64 slots) provides dense lowest-numbered POSIX file descriptors (`0, 1, 2, ...`), `dup`/`dup3`, and `O_CLOEXEC` semantics.
  - `HandleTable` (`src/ob/handle.zig`) preserves 11-bit ABA generation tags and monotonic `Rights` attenuation for native capabilities (`VmObject`, `Channel`, `Process`, `FileObject`).

---

## 2. Mount Topology & Filesystems

`src/subsystems/vfs/mount.zig` normalizes relative/absolute paths (resolving `.` and `..` without escaping `/`) and routes lookups by longest matching mount prefix:

| Mountpoint | Implementation | Characteristics |
| :--- | :--- | :--- |
| `/` | `tarfs` (`src/subsystems/vfs/tarfs.zig`) | Read-only USTAR archive backed by Limine `BootModule` (`/boot/initrd.tar`). Parsed via freestanding `std.tar.Iterator` over `std.Io.Reader.fixed` with **zero-copy** payload slices directly into HHDM memory (`fixed_reader.seek`). |
| `/tmp` | `ramfs` (`src/subsystems/vfs/ramfs.zig`) | Writable heap-backed filesystem supporting `create`, `mkdir`, `write`, `truncate`, `readdir`, `unlink`, and `asVmo`. Protected by a Rank-3 `IrqSpinLock` with zero blocking I/O under lock. |
| `/dev` | `devfs` (`src/subsystems/vfs/devfs.zig`) | Pseudo-devices `/dev/null`, `/dev/zero`, and `/dev/console`. |
| `/data` | `fatfs` (`src/subsystems/vfs/fatfs.zig`) | Writable FAT32 volume on an optional VirtIO-MMIO disk. |
| *(anonymous)* | `pipe` (`src/subsystems/vfs/pipe.zig`) | Connected `(read_file, write_file)` `FileObject` pair backed by a 4 KiB `RingBuffer` and paired `WaitQueue`s under a Rank-4 `IrqSpinLock` (`.ipc_channel < .scheduler_rq`). Delivers immediate EOF when all writers close and `error.BrokenPipe` (`-EPIPE`) when all readers close. |

---

## 3. Deterministic USTAR Initrd Pipeline

1. `build.zig` cross-compiles all standalone userspace applications under `user/apps/{init,sh,ls,cat,echo,utest}.zig` for `riscv64-freestanding-none` (`+m,+a,+c`, `-f,-d,-v,-relax`, without `reserve_x4`) using `user/linker.ld` and `user/lib/crt0.S`.
2. `tools/mktar.zig` packs `/bin/*`, `/etc/motd`, and mountpoint directories (`bin`, `etc`, `tmp`, `dev`, `data`) into `zig-out/img/initrd.tar` using Zig 0.17.1's `std.tar.Writer` with `mtime = 0`.
3. `tools/mkimage.zig --initrd` places `initrd.tar` at `/boot/initrd.tar` inside the 64 MiB GPT+FAT32 UEFI image alongside `/boot/cater.elf`, `/limine.conf`, and `/EFI/BOOT/BOOTRISCV64.EFI`.
4. Limine v11 loads `/boot/initrd.tar` via `LimineModuleRequest` (`src/boot/limine.zig`), exposing it cleanly through `BootInfo.modules`. `mm/kernel_space.zig` maps all boot modules in HHDM before `vfs.initFromBootInfo` mounts `tarfs`.

---

## 4. PLIC Interrupt-Driven NS16550A Console

- **Discovery & Routing**: `src/drivers/bus/fdt.zig` reads the UART MMIO base and `interrupts` cell (IRQ 10 on QEMU `virt`) from the Flattened Device Tree. After `mm/kernel_space.zig` maps UART and PLIC MMIO ranges, `main.zig` enables NS16550A Receiver Data Available interrupts (`IER.ERBFI = 0x01`) and configures PLIC S-mode context `hart_id * 2 + 1` on the BSP.
- **Top-Half ISR & Blocking Readers**:
  - External traps (`scause == IRQ_S_EXT`) claim the pending IRQ from `plic.primary`, invoke `ns16550a.primary.handleIrq()`, and complete the IRQ.
  - `handleIrq()` drains the hardware RX FIFO into a 1024-byte `RingBuffer` protected by a **Rank-4** `IrqSpinLock` (`.ipc_channel`, strictly below Rank-6 `RunQueue.lock`) and wakes all threads sleeping on `rx_waiters`.
  - `/dev/console` reads block cleanly on `rx_waiters.sleepLocked` without busy-polling; `/dev/console` writes mirror output to both the NS16550A serial port (expanding `\n` -> `\r\n`) and the 1280×800 Flanterm graphical framebuffer.

## 5. Persistent storage

### Disk lifecycle

`tools/qemu_runner.zig` attaches the generated EFI image read-only. For interactive runs it reuses `cater-data.img` in the project root. If the file is missing, `tools/mkimage.zig` initializes a 128,990-sector FAT32 volume and publishes it with an atomic link that cannot replace an existing file. This image has a FAT boot sector at LBA 0 and no partition table. Rebuilding or cleaning `zig-out` leaves it intact.

The driver scans enabled `virtio,mmio` nodes and selects the first writable block device that supports flush. An absent device or failed volume check leaves the read-only initrd mountpoint in place. The kernel never formats media.

### Block I/O

`src/drivers/block/device.zig` checks sector numbers against capacity and exposes read, write and flush operations. The [VirtIO specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) describes the split ring, MMIO transport and block requests in sections 2.7, 4.2 and 5.2.

`virtio_blk.zig` supports legacy and modern MMIO on the coherent QEMU platform. Two pinned physical pages hold an eight-entry queue, a request header, a 512-byte bounce buffer and status. Only one request can be outstanding. A rank-1 mutex serializes volume operations and queue access in thread context with interrupts enabled. The HAL orders DMA memory and MMIO writes. The driver polls for completion for up to two seconds. A timeout or invalid completion stops further submissions and keeps the DMA pages pinned to isolate late writes.

### Supported volume

`fat32.zig` checks the boot sector, geometry, both FAT copies and every live chain before mounting. It rejects cycles, shared clusters, out-of-range links and mismatches between file length and chain length. The [FAT layout reference](https://elm-chan.org/docs/fat_e.html) describes the boot sector, cluster numbers and short directory entries.

- The launcher creates a `CATER DATA` volume with 512-byte clusters and a preallocated eight-cluster root. It supports 128 regular files. Names are case-insensitive ASCII 8.3 and appear in lowercase in directory listings. Subdirectories, long names and file-backed mappings are unsupported on this volume.
- The VFS supports create, read, write, append, seek, stat, directory listing, truncation to zero and unlink. Unlinking an open file returns `EBUSY`. A full root or exhausted clusters return `ENOSPC`. Device errors return `EIO` and disable further data transfers for that mount.
- Extension zeroes holes and flushes data and both FATs before publishing the new size. Truncation and deletion flush the directory update before releasing clusters. FSInfo free-space hints remain unknown. There is no journal. A power failure during an update can leave orphaned clusters or a volume that fails validation. Keep backups of important images.

### Verification

`zig build test` exercises the filesystem with a simulated disk, including corrupt metadata, fragmented chains, partial writes and failed flushes. `zig build test-qemu` creates a fresh temporary disk for two QEMU processes. The first PID 1 writes a file spanning three sectors and checks truncation, unlink and space errors. The next PID 1 checks the saved length, every byte and the directory listing. The launcher requires separate save and restore markers and successful exits from both boots.
