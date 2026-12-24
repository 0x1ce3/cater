# Virtual filesystems and persistent storage

## 1. VFS objects

POSIX file descriptors and native handles can refer to the same open `FileObject`.

- **`Vnode` (`src/subsystems/vfs/vnode.zig`)**: Reference-counted filesystem node exposing a polymorphic `VnodeOps` VTable (`read`, `write`, `append`, `lookup`, `parent`, `rename`, `readdir`, `create`, `mkdir`, `link`, `symlink`, `chmod`, `unlink`, `truncate`, `stat`, `asVmo`, `follow`, `readlink`, `open_instance`, `destroy`).
- **`FileObject` (`src/subsystems/vfs/file_object.zig`)**: Embeds `ob.ObjectHeader` with `ObjectType.file`, carrying a retained `*Vnode`, open flags, an atomic byte offset and a [serialized directory cursor](../architecture/concurrency-and-smp.md#directory-lifetime-and-iteration). Because `FileObject` is a first-class kernel object:
  - When the filesystem supplies `asVmo`, it exports file contents as a `VmObject` (`FileObject.asVmo()`) for private mappings and Cater Native `file_as_vmo`. The `share` operation supplies common frames for [shared mappings](../userspace/files.md#file-mappings-and-writeback).
  - It can be placed into a process `HandleTable` and transferred across processes over `Channel` IPC with capability rights.
- **`FdTable` vs `HandleTable`**:
  - `FdTable` (`src/subsystems/proc/fd_table.zig`, Rank-3 lock, 64 slots) provides dense lowest-numbered POSIX file descriptors (`0, 1, 2, ...`), `dup`/`dup3`, and `O_CLOEXEC` semantics.
  - `HandleTable` (`src/ob/handle.zig`) preserves 11-bit ABA generation tags and monotonic `Rights` attenuation for native capabilities (`VmObject`, `Channel`, `Process`, `FileObject`).

---

## 2. Mount Topology & Filesystems

The [component walker](../../src/subsystems/vfs/mount.zig) starts at the namespace root, a working directory or a [directory descriptor](../userspace/files.md#directory-descriptors). Each component must exist before the walker can advance through `..`. For example, `missing/../etc` fails with `ENOENT` and `file/..` fails with `ENOTDIR`. A trailing slash requires a directory.

Each procfs link resolves directly to a retained target. The walker follows up to 40 links per path, including intermediate components, and releases the previous vnode after acquiring its successor. `readlinkat` and `AT_SYMLINK_NOFOLLOW` can select the final link. A trailing slash requires a directory target. `O_NOFOLLOW` on a final link returns `ELOOP`, while `O_CREAT | O_EXCL` recognizes an existing link. On ext volumes and `/tmp` the walker resolves relative targets from the directory containing each link. Absolute targets restart at the namespace root. Two alternating buffers bound expansion to 4095 bytes without recursion.

Boot registers each mounted root and its containing directory. Descending through a mount point selects its root. Directory enumeration uses the mounted inode and type so that a child lookup and a directory entry agree. Ascending from that root returns the containing directory, and `/..` stays at `/`. The boot archive stores immutable names and parent links. RAM directory moves update both under the tree lock. On FAT volumes each subdirectory points to its owning record, so opening its parent follows the current record even after a cross-directory move.

| Mountpoint | Implementation | Characteristics |
| :--- | :--- | :--- |
| `/` | `tarfs` (`src/subsystems/vfs/tarfs.zig`) | Read-only USTAR archive backed by Limine `BootModule` (`/boot/initrd.tar`). Parsed via freestanding `std.tar.Iterator` over `std.Io.Reader.fixed` with **zero-copy** payload slices directly into HHDM memory (`fixed_reader.seek`). |
| `/tmp` | [Volatile ext2](#temporary-volumes) | A private, sparse memory device uses the same lwext4 driver as persistent ext volumes. The filesystem starts empty on each boot. |
| `/dev` | `devfs` (`src/subsystems/vfs/devfs.zig`) | `/dev/null`, `/dev/zero`, `/dev/console`, `/dev/tty`, [pseudoterminals](drivers.md#pseudoterminal-lifetime), optional [random devices](drivers.md#8-virtio-entropy) and the optional [hardware clock](../userspace/processes.md#wall-clock-and-deadlines). |
| `/proc` | [`procfs`](../../src/subsystems/procfs/mod.zig) | Read-only [process and thread records](../userspace/processes.md#process-inspection), live links and descriptor inspection. |
| `/data` | [FatFs](../../src/subsystems/vfs/fat_vfs.zig) or [extfs](../../src/subsystems/vfs/extfs.zig) | The optional VirtIO disk holds FAT32 by default. Other choices are FAT12, FAT16, exFAT, ext2, ext3 and ext4. |
| `/media` | [Read-only media](../../src/subsystems/vfs/media.zig) | One optional ISO 9660 or NTFS volume independent of the data disk. |
| *(anonymous)* | [`pipe`](../../src/subsystems/vfs/pipe.zig) | Two directions share an inode, capacity and queue. Closing the last writer gives EOF after draining. Closing the last reader breaks subsequent writes. |

## Read-only media

The [VirtIO block driver](../../src/drivers/block/virtio_blk.zig) accepts
one writable queue with flush support and two read-only queues, including
the EFI disk. The driver publishes write and flush callbacks together
only for writable disks. Read-only views expose just the read callback.
The block interface rejects writes before driver dispatch. Discovery order
does not decide which device backs `/data`.

The [reader](../../src/subsystems/vfs/media_reader.zig) recognizes
ISO 9660 and NTFS signatures on read-only media. Each library receives
bounded byte reads and returns copied names, keys and lengths. A mount
mutex protects the library and one cached sector. NTFS-3G has a single
instance reservation for its shared encoding and error state. Before
the mount becomes visible the reader enumerates the root. Child scans
publish whole directories on demand and retain them until final close.
A child vnode retains the root. The final release frees directory storage
iteratively. Failed scans discard their partial results.

The [lib9660 bridge](../../src/subsystems/vfs/iso9660_bridge.c) accepts
2048-byte logical blocks and single contiguous file extents. It scans up
to 32 descriptors, rejects interleaving and checks each extent against
the declared volume. The [NTFS-3G bridge](../../src/subsystems/vfs/ntfs_bridge.c)
opens an unpartitioned volume in read-only forensic mode with no journal
repair. It omits DOS aliases, metadata files, encrypted files and reparse
points. Both use the VFS component limit of 128 UTF-8 bytes. Lookup prefers
exact spelling and then matches ASCII letters without regard to case.
Directories with invalid names, duplicate entries or an ancestor cycle
fail their scan. Files have mode 0444 and directories 0555. Private
mappings use copied bytes. See the [guest guide](../guides/storage.md#importing-read-only-media).

## Temporary volumes

The [memory device](../../src/subsystems/vfs/ext_memory.zig) backs
`/tmp` and the fallback root used when there is no initrd. Each instance
owns a separate 64 MiB address space. A single 4 KiB ext2 block group
holds 4096 inodes. The formatter writes directly into a private index,
skipping untouched zero blocks. Before publishing the mount the adapter
removes the recovery directory and sets the root mode to `0777`.

Normal operations use the [ext mount mutex](../../src/subsystems/vfs/extfs.zig)
and the same private transaction pages as persistent files. The memory
device reserves any missing blocks before replacing live bytes.
Allocation failure frees the reservations. A successful edit compares
the allocation maps returned by lwext4 to release discarded data and
indirect blocks. The device needs no persistent recovery log.

Each socket endpoint binds to the stable VFS identity. Renaming or
replacing its path cannot let stale cleanup delete a new occupant,
even if the filesystem recycles the same disk inode.

## ext2

The [lwext4 adapter](../../src/subsystems/vfs/lwext4.zig) serves ext2,
ext3 and ext4. Its [private C bridge](../../src/subsystems/vfs/lwext4_bridge.c)
operates on inode numbers and per-operation caches. It never registers a
global path prefix. A sleepable mount mutex serializes the vnode cache
and each transaction. The [offline checker](../../src/ext_image.zig)
uses the same code on host devices. The common ext signature selects
this driver exclusively. Only host tools format external images. See the
[guest guide](../guides/storage.md#using-ext2) and the
[distribution profiles](../../DISTRIBUTION.md).

| Property | Supported subset |
| --- | --- |
| Layout | Clean unpartitioned ext volumes with 1, 2 or 4 KiB blocks, up to 1 GiB and 65536 inodes. The length must be a multiple of 4096 bytes. The formatter creates a 32 MiB volume with 1024 inodes. |
| Features | Indirect pointers, indexed directories, and in full builds extents and supported metadata checksums. A stored checksum seed must match the current UUID. Reject active orphan cleanup, foreign journal recovery, multi-mount protection and unsupported incompatibility flags. |
| Files | Regular files, directories, socket inodes and symbolic links. Files up to 128 MiB. Reads from holes return zero. Truncation clears a partial tail. No special device nodes or public extended attribute and ACL APIs. |
| Names | Case-sensitive, up to 128 bytes per component. Symbolic targets must fit in one filesystem block with room for a terminator. |
| Metadata | One guest identity. Modes, link counts and second-resolution times persist. Access checks use owner bits. Reads leave access times unchanged. |

Mount checks allocation counts, live directory names, types, link counts,
parent relationships and reachability. This check cannot replace a complete
offline `e2fsck`. The Linux [superblock fields](https://docs.kernel.org/filesystems/ext4/super.html)
identify clean orphan files and UUID-derived seeds. Treat imported volumes
as trusted system inputs and keep a backup.

The [redo log](../../src/subsystems/vfs/block_journal.zig) occupies 9232
sectors outside the filesystem. A transaction stages dirty 4096-byte pages.
It writes up to 1152 page images and destination numbers, flushes, publishes
a checksummed single-sector record, flushes, updates home blocks, flushes
and clears the record durably. Recovery verifies the UUID, bounds, unique
destinations, checksums and projected volume before replaying. Replay is
idempotent. Atomic 512-byte writes and working flushes are required.
This protects Cater operations independently of the Linux journal inside
ext3 and ext4. Large system calls can commit a prefix.

Raw images ending at the filesystem boundary have no tail. The driver
marks them unclean and flushes before touching home blocks. An interruption
may require offline repair. It never treats arbitrary trailing bytes as
free space. Failed device commits freeze that mount. Preparation errors
discard all staged data.

Each linked inode owns one cached vnode. Hard links share that identity,
so locks and mode changes apply to every alias. After removal, another
name can identify the same inode. Before deleting the last name of an
open regular file, the driver asks lwext4 for mapped blocks and copies
occupied pages to sparse RAM. Truncation and writes on the detached
inode preserve holes. Allocation failure leaves the name and data
intact. Existing descriptions keep the old identity and release it without
blocking on disk I/O. Open directories remain busy. The driver supports
private mappings and native snapshots. Shared file mappings use the FatFs backend.

## Anonymous pipes

A [circular buffer](../../src/subsystems/vfs/pipe_buffer.zig) starts with one page. The actual allocation is a power of two between 4096 and 65536 bytes. A larger request fails with `EPERM`. Shrinking below the occupied size fails with `EBUSY`. Creation and resize have separate allocation rollback tests. Readers can sample queue length and capacity in a single [descriptor record](../userspace/processes.md#process-inspection).

`write` and `writev` publish requests of at most `PIPE_BUF` (4096 bytes) as one unit. An interrupted wait or a vector fault before publication leaves no partial record. Larger writes may interleave and return short counts. [Pipe transfers](../userspace/files.md#file-and-pipe-transfers) may accept just the available space. The [reservation protocol](../architecture/concurrency-and-smp.md#pipe-reservations) lets a reader release the ring lock during usercopy or a blocked socket send.

---

## Advisory locks

[The lock registry](../../src/subsystems/vfs/advisory.zig) uses the VFS inode number. A rename or a new FAT vnode wrapper preserves the identity of the file. Replacing a name gives its new occupant a different identity. A lock is an in-memory grant and disappears across reboot. An unlinked file can retain locks through an open description.

[Range updates](../../src/subsystems/vfs/lock_state.zig) operate on inclusive byte intervals. To replace a range, copy unaffected grants, clip overlapping grants from the same owner and merge adjacent ranges of equal mode. The inactive bank becomes visible only after the entire change fits. A failed split leaves the old records intact. The system admits 256 grants and 128 waiting requests across all processes.

[`/proc/locks`](../../src/subsystems/procfs/locks.zig) renders a consistent snapshot of `POSIX`, `OFDLCK` and `FLOCK` records per open file. Each line contains an ID, lock family, `ADVISORY`, mode, PID, `00:00:inode`, first byte and last byte or `EOF`. A waiting request follows the first conflicting grant under the same ID with an arrow. IDs have meaning only within one snapshot. Numeric ownership keys remain private. [The SDK decoder](../../user/lib/locks.zig) handles lines split across reads. Use [`lslocks`](../guides/io.md#advisory-locks) for filtering.

## System log nodes

[Devfs](../../src/subsystems/vfs/devfs.zig) publishes `/dev/kmsg` as a character device and reserves `/dev/log` for an optional Unix socket. Each successful bind creates a distinct socket inode. Lookup retains the current node under the namespace lock. Unlink detaches its name before releasing the reference. The [foreground receiver](../../user/apps/syslogd.zig) uses the bound socket identity for cleanup so an earlier owner cannot remove a replacement. Closing an ordinary socket alone leaves its pathname intact.

[Log streams](../../src/subsystems/vfs/log_stream.zig) retain the path node separately from the open instance. The [VFS](../../src/subsystems/vfs/vnode.zig) checks for byte access before accepting positional transfers or mappings. This keeps `/proc/kmsg` a regular file in directory listings while preserving its shared stream semantics. The [system call interface](../userspace/files.md#system-logs) documents copyout, clear marks and readiness.

The [file receiver](../../user/apps/syslog_file.zig) opens only regular files for append, rejects a final symlink and checks the current file identity before renaming archives. The archive chain moves from the highest index down to zero. Each FAT32 rename uses normal journal protection. The entire sequence is not a single transaction. Use one service per output file, and send `SIGHUP` after an external rename.

## File notifications

Ext inodes, boot archive entries and FAT records own a [notification target](../../src/subsystems/vfs/notify_state.zig) with the parent inode and current component. Watches use inode numbers. They never retain a vnode or prevent FAT32 unlink. Long and short FAT names share a watch. A rename publishes the old and new parent names under one nonzero cookie and reports `IN_MOVE_SELF` to the subject. A replacement retires the displaced inode. Ext files may keep their descriptor after unlink, delaying `IN_DELETE_SELF` and `IN_IGNORED` until the final release.

The [registry](../../src/subsystems/vfs/notify.zig) accepts 32 queues, each with 64 watches and 128 regular records. Each queue reserves space for one overflow marker with watch number `-1`. Consecutive identical unread records may coalesce. The descriptor table limit and instance limit both return `EMFILE`. Exhausting the watch set returns `ENOSPC`. Inspect the `anon_inode:inotify` link, `inotify-bytes` and hexadecimal watch rows in `/proc/PID/fdinfo/N`. The [queue interface](../userspace/files.md#file-notifications) reports successful opens, final closes, data transfers, directory reads, truncation and explicit timestamp changes. A fresh creation does not truncate its already empty file again.

There are no recursive watches, unmount events or notifications for memory-mapped stores. Changes to generated procfs and devfs entries are outside the watched filesystems. A directory watch reports its direct children. Watching a path that resolves to an unsupported target returns `EOPNOTSUPP`.

## 3. Deterministic USTAR Initrd Pipeline

1. `build.zig` cross-compiles the standalone userspace applications in the [build manifest](../../tools/artifacts.zig) for the selected freestanding target using `user/linker.ld` and `user/lib/crt0_<arch>.S`.
2. The build also constructs the [Linux fixtures](../userspace/overview.md#dynamic-linux-programs). `tools/mktar.zig` packs `/bin`, `/usr/bin`, `/lib`, `/etc` and the mountpoint directories into `initrd.tar` with `std.tar.Writer` and `mtime = 0`. Only digest-checked programs and the interpreter are extracted from the pinned archives.
3. `tools/mkimage.zig --initrd` places `initrd.tar` at `/boot/initrd.tar` inside the 64 MiB GPT+FAT32 UEFI image alongside `/boot/cater.elf`, `/limine.conf`, and the selected Limine application in `/EFI/BOOT`.
4. Limine v11 loads `/boot/initrd.tar` via `LimineModuleRequest` (`src/boot/limine.zig`), exposing it cleanly through `BootInfo.modules`. `mm/kernel_space.zig` maps all boot modules in HHDM before `vfs.initFromBootInfo` mounts `tarfs`.

---

## 5. Persistent storage

## Disk lifecycle

The [launcher](../../tools/qemu_runner.zig) attaches the generated EFI
image read-only. [FatFs](../../src/fat_image.zig) populates the FAT32
partition within the GPT disk. Interactive data volumes are separate,
unpartitioned files. Each [choice](../../tools/data_disk.zig) has a
dedicated path. The default is `cater-fat32.img`. A new disk is published
atomically, without replacing an existing path. Existing disks must match
the requested family. Rebuilding and cleaning `zig-out` leaves them intact.

The kernel probes enabled `virtio,mmio` nodes first, then PCI endpoints. It selects the first writable block device that supports flush. An absent device or failed volume check leaves the read-only initrd mountpoint in place. The kernel never formats attached media.

## Block I/O

`src/drivers/block/device.zig` checks sector numbers against capacity and exposes read, write and flush operations. The [VirtIO specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) describes the split ring, MMIO transport and block requests in sections 2.7, 4.2 and 5.2.

`virtio_blk.zig` supports legacy MMIO, modern MMIO and modern PCI on both QEMU `virt` machines. The Q35 guest uses the same modern PCI disk path. Two pinned physical pages hold an eight-entry queue, a request header, a 512-byte bounce buffer and status. Only one request can be outstanding. A rank-1 mutex serializes volume operations and queue access in thread context with interrupts enabled. The HAL orders DMA memory and MMIO writes. The driver polls for completion for up to two seconds. A timeout or invalid completion stops further submissions and keeps the DMA pages pinned to isolate late writes.

## Supported volume

The [FatFs binding](../../src/subsystems/vfs/fatfs.zig) translates file
operations, UTF-8 names and allocation queries through a [private C
bridge](../../src/subsystems/vfs/fatfs_bridge.c). The upstream
[FatFs library](https://elm-chan.org/fsw/ff/) owns all on-disk allocation,
formatting and directory changes. Host and kernel code use the same
block interface. A mount owns one drive slot. The mount mutex serializes
the library, the [directory tree](../../src/subsystems/vfs/fat_volume.zig)
and [shared mappings](../../src/subsystems/vfs/fat_vfs.zig).

- **Layout.** The home area is at most 1 GiB, in 512-byte sectors. Protected
  disks use an integral number of 4 KiB pages. FAT12 and FAT16 have a
  fixed root directory. FAT32 and exFAT can grow the root. See
  [formatter defaults](../guides/storage.md#choosing-a-fat-disk).
- **Import.** Use clean, trusted, unpartitioned volumes. Protected FAT32
  uses two FATs, root cluster 2, at least eight reserved sectors, and
  conventional FSInfo and backup offsets when present. exFAT requires
  a single FAT, a contiguous allocation bitmap and fully initialized file
  streams. Pending foreign repairs require the original filesystem tools.
- **Names.** Each component fits in 128 UTF-8 bytes. The VFS rejects
  invalid UTF-8, reserved characters and trailing spaces or periods.
  FatFs handles Unicode comparison and short-name allocation. DOS aliases
  use code page 437. exFAT has no short names.
- **Identity.** An open record retains its inode, file mapping and watch
  targets across a move. A file cannot be deleted or replaced while open.
  Nonempty directories and cycles are rejected. DOS read-only files reject
  writes. Use an ext volume for Unix modes and links.

## File times

[File timestamps](../../src/subsystems/vfs/timestamps.zig) distinguish data modification, metadata change, access and optional birth. Filesystem owners serialize a complete pair of [requested times](../userspace/files.md#file-timestamps). Content changes update modification and change times. Moving a name changes the source record's change time and updates the affected parent directories. Reads use relative access time, updating after a change or after a day. The read-only archive keeps its deterministic zero times.

- [Volatile ext2](#temporary-volumes) retains nanosecond times and birth in the vnode cache. The mount mutex covers the entire record. A detached open file keeps its times and reports zero links.
- [The FAT family](../../src/subsystems/vfs/fat_time.zig) uses UTC dates in 1980–2107 and clamps out-of-range values. It stores creation in hundredths of a second, modification in two-second units and access as a date. See the [Linux FAT time conversions](https://github.com/torvalds/linux/blob/master/fs/fat/misc.c). An omitted field keeps its original bytes. An absent or invalid birth date stays unavailable. The root has no short entry, so its times last until unmount. Change time is live in memory and starts from last write after a remount.
- Entry dates share the journal transaction with their data or namespace change. Repeated reads within a day need no additional disk writes. A shared mapping updates modification time on dirty writeback. Setting explicit times first drains earlier mapped writes under the volume mutex. Comparing clean pages to disk leaves the timestamps intact.

## Write ordering and failures

The [sector adapter](../../src/subsystems/vfs/fat_storage.zig) keeps
FatFs writes private to one operation. The library sees earlier writes
during the same edit. The adapter mirrors updated FAT32 FSInfo when a
backup exists. Allocation, short writes, metadata changes and errors are
resolved before changing the cached namespace. An aborted operation drops
its pages and restores the FatFs window and free-space hints.

The [block log](../../src/subsystems/vfs/block_journal.zig) uses the same
publish, flush and replay sequence as the [ext backend](#ext2). Its
volume identity includes the family marker, sector count and serial number.
An interrupted transaction is either invisible or fully projected onto
the disk before validation. Only a validated projection can be replayed.
A failed device commit freezes that mount. Raw disks have no recovery
tail. A crash on raw media can require offline repair.

Create, rename, unlink and resize each use one transaction. New bytes
read as zero even across truncate and regrowth. A transaction can stage
1152 pages including metadata. A large zero-filled gap or extension can
exceed that budget and return `ENOSPC` without changing the file. Data
writes and mapping writeback commit up to 4096 payload bytes at a time.
An interruption can leave a committed prefix. The device must provide
atomic 512-byte writes, working flushes and an exclusive writer.

## Offline integrity checks

[fatcheck](../guides/storage.md#checking-a-data-disk) reads a stopped disk
into a [private snapshot](../../tools/inspect_disk.zig) and checks a second
read against its SHA-256. A mismatch produces `ImageChanged`. Matching
reads cannot exclude a concurrent writer. No inspection operation applies
a pending log or repairs the source.

The [FAT32 scanner](../../src/subsystems/vfs/fat_audit.zig) verifies
geometry, backup records, FSInfo signatures and hints, FAT copies,
directory slots, dot entries, aliases and live chain ownership. It reports
cycles, cross-links, length mismatches and unclaimed clusters with sector
and slot coordinates. Other families use FatFs chain traversal, an
independent ownership bitmap and a comparison against FAT copies or
the exFAT allocation bitmap. The iterative walk rejects duplicate owners
before descending into their directories.

Use `--json` to read `image`, `sha256`, `unchanged` and `report`. The
report includes the family, status, file and directory counts and cluster
usage. A corrupt image can have incomplete counts. This is a structural
check. It cannot validate arbitrary file contents. Use the independent
host tools on a [raw export](../guides/storage.md#importing-and-exporting-fat-images).

## Verification

The [host suite](../../src/subsystems/vfs/fat_volume_test.zig) interrupts
ten FAT32 operations at each sector write and flush and interrupts replay
again. The test compares bytes, parent links, names and free space after
remount. It also checks interrupted growth on all four formats, including
the exFAT boot sector's usage percentage.

The [QEMU runner](../../tools/qemu_runner.zig) interrupts a private log
commit after three home-sector writes. It blanks the first FAT sector and
the root sector while retaining their committed images. The next boot must
report replay and restore the saved data. The full self-test requires
`clean`, `replay` and `clean` reports. The projected counts must agree with
the original. Only the 1031-byte test file remains after guest cleanup.

`zig build test` covers fragmented directories, aliases, UTF-16 sequences spanning slots, malformed metadata, allocation failures, partial writes and failed flushes on an in-memory disk. Ten mutations include equal-length overwrite and explicit retiming. Each sector or flush interruption must recover the corresponding data, directory membership and dates together. It also tests shell quoting and syntax errors before redirection.

`zig build test-qemu` runs two QEMU processes against the same temporary disk. The first PID 1 writes a three-sector file and a second file in a nested directory. The next PID 1 verifies both payloads, checks the long name in the directory listing, then removes the nested file and its directories. Both boots check that an open file cannot be unlinked through its alias. The launcher requires distinct save and restore markers and successful exits from both processes.

Suite 32 moves a working directory's ancestor from a forked child on both writable mounts. It checks directory aliases, invalid bases, exhausted descriptors, cursor recovery after a failed copy, mount traversal and a working directory longer than a single input path. Suite 33 runs the installed `cp`, `cmp` and `find` binaries. It copies an 8209-byte binary and an empty file, rejects self-copy and a busy replacement, verifies the persisted bytes after replay, then removes the directories. Any leaked staging file prevents the final cleanup.

Suite 34 reserves a 1 GiB range on an empty file, then grows it through live mappings. It exercises file and kernel-copy faults, append, shrink from a forked child, `SIGBUS` isolation, regrowth, insufficient space, `O_TRUNC` and the installed sizing and probing commands. Suite 35 touches 73 pages and checks that 64 translations remain in the primary view. It verifies alias revocation, dirty eviction, reverse traversal, a partial final page and a middle unmap. The second boot reads the saved markers again and removes the file.
