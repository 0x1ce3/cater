# Cater Hybrid VFS Executive, Initrd & Interrupt-Driven Console

This specification describes Cater's Layer 3 Hybrid Virtual Filesystem (`src/subsystems/vfs/`), its fusion with Layer 2 `ob.ObjectHeader` capabilities, the deterministic USTAR Initrd pipeline, and PLIC interrupt-driven NS16550A console input.

---

## 1. Hybrid VFS & Object Model Fusion

Rather than treating POSIX files and kernel capability objects as separate worlds, Cater unifies them at `FileObject` while keeping descriptor tables cleanly specialized:

- **`Vnode` (`src/subsystems/vfs/vnode.zig`)**: Reference-counted filesystem node exposing a polymorphic `VnodeOps` VTable (`read`, `write`, `lookup`, `readdir`, `create`, `mkdir`, `unlink`, `truncate`, `stat`, `asVmo`, `destroy`).
- **`FileObject` (`src/subsystems/vfs/file_object.zig`)**: Embeds `ob.ObjectHeader` with `ObjectType.file`, carrying a retained `*Vnode`, open flags, and atomic stream/directory cursors (`offset`, `dir_cursor`). Because `FileObject` is a first-class kernel object:
  - It exports file contents as a `VmObject` (`FileObject.asVmo()`) used directly by both POSIX file-backed `mmap` and Cater Native `file_as_vmo`.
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
| *(anonymous)* | `pipe` (`src/subsystems/vfs/pipe.zig`) | Connected `(read_file, write_file)` `FileObject` pair backed by a 4 KiB `RingBuffer` and paired `WaitQueue`s under a Rank-4 `IrqSpinLock` (`.ipc_channel < .scheduler_rq`). Delivers immediate EOF when all writers close and `error.BrokenPipe` (`-EPIPE`) when all readers close. |

---

## 3. Deterministic USTAR Initrd Pipeline

1. `build.zig` cross-compiles all standalone userspace applications under `user/apps/{init,sh,ls,cat,echo,utest}.zig` for `riscv64-freestanding-none` (`+m,+a,+c`, `-f,-d,-v,-relax`, without `reserve_x4`) using `user/linker.ld` and `user/lib/crt0.S`.
2. `tools/mktar.zig` packs `/bin/*`, `/etc/motd`, and mountpoint directories (`bin`, `etc`, `tmp`, `dev`) into `zig-out/img/initrd.tar` using Zig 0.17.1's `std.tar.Writer` with `mtime = 0`.
3. `tools/mkimage.zig --initrd` places `initrd.tar` at `/boot/initrd.tar` inside the 64 MiB GPT+FAT32 UEFI image alongside `/boot/cater.elf`, `/limine.conf`, and `/EFI/BOOT/BOOTRISCV64.EFI`.
4. Limine v11 loads `/boot/initrd.tar` via `LimineModuleRequest` (`src/boot/limine.zig`), exposing it cleanly through `BootInfo.modules`. `mm/kernel_space.zig` maps all boot modules in HHDM before `vfs.initFromBootInfo` mounts `tarfs`.

---

## 4. PLIC Interrupt-Driven NS16550A Console

- **Discovery & Routing**: `src/drivers/bus/fdt.zig` reads the UART MMIO base and `interrupts` cell (IRQ 10 on QEMU `virt`) from the Flattened Device Tree. After `mm/kernel_space.zig` maps UART and PLIC MMIO ranges, `main.zig` enables NS16550A Receiver Data Available interrupts (`IER.ERBFI = 0x01`) and configures PLIC S-mode context `hart_id * 2 + 1` on the BSP.
- **Top-Half ISR & Blocking Readers**:
  - External traps (`scause == IRQ_S_EXT`) claim the pending IRQ from `plic.primary`, invoke `ns16550a.primary.handleIrq()`, and complete the IRQ.
  - `handleIrq()` drains the hardware RX FIFO into a 1024-byte `RingBuffer` protected by a **Rank-4** `IrqSpinLock` (`.ipc_channel`, strictly below Rank-6 `RunQueue.lock`) and wakes all threads sleeping on `rx_waiters`.
  - `/dev/console` reads block cleanly on `rx_waiters.sleepLocked` without busy-polling; `/dev/console` writes mirror output to both the NS16550A serial port (expanding `\n` -> `\r\n`) and the 1280×800 Flanterm graphical framebuffer.
