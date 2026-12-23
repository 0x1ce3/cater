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

Boot registers each mounted root and its containing directory. Descending through a mount point selects its root. Directory enumeration uses the mounted inode and type so that a child lookup and a directory entry agree. Ascending from that root returns the containing directory, and `/..` stays at `/`. The boot archive stores immutable names and parent links. RAM directory moves update both under the tree lock. On FAT32 each subdirectory points to its owning record, so opening its parent follows the current record even after a cross-directory move.

| Mountpoint | Implementation | Characteristics |
| :--- | :--- | :--- |
| `/` | `tarfs` (`src/subsystems/vfs/tarfs.zig`) | Read-only USTAR archive backed by Limine `BootModule` (`/boot/initrd.tar`). Parsed via freestanding `std.tar.Iterator` over `std.Io.Reader.fixed` with **zero-copy** payload slices directly into HHDM memory (`fixed_reader.seek`). |
| `/tmp` | `ramfs` (`src/subsystems/vfs/ramfs.zig`) | Writable heap-backed filesystem supporting `create`, `mkdir`, `write`, `truncate`, `readdir`, `rename`, `unlink` and `asVmo`. Rank-3 locks protect the tree and individual file contents. No blocking I/O occurs under these locks. |
| `/dev` | `devfs` (`src/subsystems/vfs/devfs.zig`) | `/dev/null`, `/dev/zero`, `/dev/console`, `/dev/tty`, [pseudoterminals](drivers.md#pseudoterminal-lifetime), optional [random devices](drivers.md#8-virtio-entropy) and the optional [hardware clock](../userspace/processes.md#wall-clock-and-deadlines). |
| `/proc` | [`procfs`](../../src/subsystems/procfs/mod.zig) | Read-only [process and thread records](../userspace/processes.md#process-inspection), live links and descriptor inspection. |
| `/data` | [fatfs](../../src/subsystems/vfs/fat_vfs.zig) or [extfs](../../src/subsystems/vfs/extfs.zig) | The optional VirtIO disk holds FAT32 by default or a separate ext2, ext3 or ext4 volume. |
| *(anonymous)* | [`pipe`](../../src/subsystems/vfs/pipe.zig) | Two directions share an inode, capacity and queue. Closing the last writer gives EOF after draining. Closing the last reader breaks subsequent writes. |

## ext2

The [lwext4 adapter](../../src/subsystems/vfs/lwext4.zig) serves ext2,
ext3 and ext4. Its [private C bridge](../../src/subsystems/vfs/lwext4_bridge.c)
operates on inode numbers and per-operation caches. It never registers a
global path prefix. A sleepable mount mutex serializes the vnode cache
and each transaction. The [offline checker](../../src/ext_image.zig)
uses the same code on host devices. The common ext signature selects
this driver exclusively. Only host tools format new images. See the
[guest guide](../guides/storage.md#using-ext2) and the
[distribution profiles](../../DISTRIBUTION.md).

| Property | Supported subset |
| --- | --- |
| Layout | Clean unpartitioned ext volumes with 1, 2 or 4 KiB blocks, up to 1 GiB and 65536 inodes. The length must be a multiple of 4096 bytes. The formatter creates a 32 MiB volume with 1024 inodes. |
| Features | Indirect pointers, indexed directories, and in full builds extents and supported metadata checksums. A stored checksum seed must match the current UUID. Reject active orphan cleanup, foreign journal recovery, multi-mount protection and unsupported incompatibility flags. |
| Files | Regular files, directories and symbolic links. Files up to 128 MiB. Reads from holes return zero. Truncation clears a partial tail. No special device nodes or public extended attribute and ACL APIs. |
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
open regular file, the driver reserves space for the contents in RAM.
Existing descriptions keep the old identity and release it without
blocking on disk I/O. Open directories remain busy. The driver supports
private mappings and native snapshots. Shared file mappings require FAT32.

## Anonymous pipes

A [circular buffer](../../src/subsystems/vfs/pipe_buffer.zig) starts with one page. The actual allocation is a power of two between 4096 and 65536 bytes. A larger request fails with `EPERM`. Shrinking below the occupied size fails with `EBUSY`. Creation and resize have separate allocation rollback tests. Readers can sample queue length and capacity in a single [descriptor record](../userspace/processes.md#process-inspection).

`write` and `writev` publish requests of at most `PIPE_BUF` (4096 bytes) as one unit. An interrupted wait or a vector fault before publication leaves no partial record. Larger writes may interleave and return short counts. [Pipe transfers](../userspace/files.md#file-and-pipe-transfers) may accept just the available space. The [reservation protocol](../architecture/concurrency-and-smp.md#pipe-reservations) lets a reader release the ring lock during usercopy or a blocked socket send.

---

## Advisory locks

[The lock registry](../../src/subsystems/vfs/advisory.zig) uses the VFS inode number. A rename or a new FAT32 vnode wrapper preserves the identity of the file. Replacing a name gives its new occupant a different identity. A lock is an in-memory grant and disappears across reboot. An unlinked file can retain locks through an open description.

[Range updates](../../src/subsystems/vfs/lock_state.zig) operate on inclusive byte intervals. To replace a range, copy unaffected grants, clip overlapping grants from the same owner and merge adjacent ranges of equal mode. The inactive bank becomes visible only after the entire change fits. A failed split leaves the old records intact. The system admits 256 grants and 128 waiting requests across all processes.

[`/proc/locks`](../../src/subsystems/procfs/locks.zig) renders a consistent snapshot of `POSIX`, `OFDLCK` and `FLOCK` records per open file. Each line contains an ID, lock family, `ADVISORY`, mode, PID, `00:00:inode`, first byte and last byte or `EOF`. A waiting request follows the first conflicting grant under the same ID with an arrow. IDs have meaning only within one snapshot. Numeric ownership keys remain private. [The SDK decoder](../../user/lib/locks.zig) handles lines split across reads. Use [`lslocks`](../guides/io.md#advisory-locks) for filtering.

## System log nodes

[Devfs](../../src/subsystems/vfs/devfs.zig) publishes `/dev/kmsg` as a character device and reserves `/dev/log` for an optional Unix socket. Each successful bind creates a distinct socket inode. Lookup retains the current node under the namespace lock. Unlink detaches its name before releasing the reference. The [foreground receiver](../../user/apps/syslogd.zig) uses the bound socket identity for cleanup so an earlier owner cannot remove a replacement. Closing an ordinary socket alone leaves its pathname intact.

[Log streams](../../src/subsystems/vfs/log_stream.zig) retain the path node separately from the open instance. The [VFS](../../src/subsystems/vfs/vnode.zig) checks for byte access before accepting positional transfers or mappings. This keeps `/proc/kmsg` a regular file in directory listings while preserving its shared stream semantics. The [system call interface](../userspace/files.md#system-logs) documents copyout, clear marks and readiness.

The [file receiver](../../user/apps/syslog_file.zig) opens only regular files for append, rejects a final symlink and checks the current file identity before renaming archives. The archive chain moves from the highest index down to zero. Each FAT32 rename uses normal journal protection. The entire sequence is not a single transaction. Use one service per output file, and send `SIGHUP` after an external rename.

## File notifications

RAM nodes, boot archive entries and FAT32 records own a [notification target](../../src/subsystems/vfs/notify_state.zig) with the parent inode and current component. Watches use inode numbers. They never retain a vnode or prevent FAT32 unlink. Long and short FAT names share a watch. A rename publishes the old and new parent names under one nonzero cookie and reports `IN_MOVE_SELF` to the subject. A replacement retires the displaced inode. RAM files may keep their descriptor after unlink, delaying `IN_DELETE_SELF` and `IN_IGNORED` until the final release.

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

`tools/qemu_runner.zig` attaches the generated EFI image read-only. For interactive runs it reuses `cater-data.img` in the project root. If the file is missing, `tools/mkimage.zig` initializes a 128,990-sector FAT32 volume and publishes it with an atomic link that cannot replace an existing file. This image has a FAT boot sector at LBA 0 and no partition table. Rebuilding or cleaning `zig-out` leaves it intact.

The kernel probes enabled `virtio,mmio` nodes first, then PCI endpoints. It selects the first writable block device that supports flush. An absent device or failed volume check leaves the read-only initrd mountpoint in place. The kernel never formats media.

## Block I/O

`src/drivers/block/device.zig` checks sector numbers against capacity and exposes read, write and flush operations. The [VirtIO specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) describes the split ring, MMIO transport and block requests in sections 2.7, 4.2 and 5.2.

`virtio_blk.zig` supports legacy MMIO, modern MMIO and modern PCI on both QEMU `virt` machines. The Q35 guest uses the same modern PCI disk path. Two pinned physical pages hold an eight-entry queue, a request header, a 512-byte bounce buffer and status. Only one request can be outstanding. A rank-1 mutex serializes volume operations and queue access in thread context with interrupts enabled. The HAL orders DMA memory and MMIO writes. The driver polls for completion for up to two seconds. A timeout or invalid completion stops further submissions and keeps the DMA pages pinned to isolate late writes.

## Supported volume

`fat32.zig` validates the boot sector, geometry, both FAT copies and every live chain before mounting. An iterative scan checks the directory tree without consuming a kernel stack frame per level. The scan rejects cycles, shared clusters, invalid parent links, duplicate names or aliases, out-of-range links and chains that disagree with file sizes. The [FAT layout reference](https://elm-chan.org/docs/fat_e.html) covers directory entries and long names.

- **Directories.** The launcher creates a `CATER DATA` volume with 512-byte clusters and an eight-cluster root. Each new subdirectory starts with one cluster containing `.` and `..`. All directories can grow and reuse deleted entries. Metadata stays in memory while the volume is mounted.
- **Names.** `vfat.zig` converts UTF-8 to VFAT UTF-16 slots, associates each sequence with a unique 8.3 alias and verifies slot order, padding and the alias checksum at mount. Directory listings preserve long names and show short-only entries in lowercase. Both names refer to the same inode and open count. ASCII letters match case-insensitively. Other characters match exactly. Each name may occupy up to 128 UTF-8 bytes. Trailing spaces, trailing periods and reserved FAT characters are invalid.
- **Operations.** Files support creation, reads, writes, append, seek, stat, [resizing](../userspace/files.md#changing-the-file-size) and unlink. Directories support creation, traversal, listing and removal when empty. Removing a nonempty directory returns `ENOTEMPTY`. Removing an open file or open empty directory returns `EBUSY`. A [rename](../userspace/files.md#moving-files) moves the source record itself. Open descriptors and shared mappings continue to address that record. The volume mutex serializes both parent updates, alias allocation and changes to the moved directory’s `..` link.
- **Compatibility.** M14 reads existing M13 images in place. An M13 kernel expects an eight-cluster root containing only short file entries. Back up the disk before using subdirectories, long names or an expanded root if you need to return to M13.

## File times

[File timestamps](../../src/subsystems/vfs/timestamps.zig) distinguish data modification, metadata change, access and optional birth. Filesystem owners serialize a complete pair of [requested times](../userspace/files.md#file-timestamps). Content changes update modification and change times. Moving a name changes the source record's change time and updates the affected parent directories. Reads use relative access time, updating after a change or after a day. The read-only archive keeps its deterministic zero times.

- [Ramfs](../../src/subsystems/vfs/ramfs.zig) stores nanoseconds. The tree lock owns directory times and link changes. The per-node lock owns regular file times. A stat samples these locks separately and reports the later change time. An unlinked open file reports zero links.
- [FAT32](../../src/subsystems/vfs/fat_time.zig) uses UTC dates in 1980–2107 and clamps out-of-range values. It stores creation in hundredths of a second, modification in two-second units and access as a date. See the [Linux FAT time conversions](https://github.com/torvalds/linux/blob/master/fs/fat/misc.c). An omitted field keeps its original bytes. An absent or invalid birth date stays unavailable. The root has no short entry, so its times last until unmount. Change time is live in memory and starts from last write after a remount.
- Short-entry dates share the journal transaction with their data or namespace change. Repeated reads within a day need no additional disk writes. A shared mapping updates modification time on dirty writeback. Setting explicit times first drains earlier mapped writes under the volume mutex. Comparing clean pages to disk leaves the timestamps intact.

## Write ordering and failures

The [journal](../../src/subsystems/vfs/fat_journal.zig) uses reserved sectors of the unpartitioned `CATER DATA` image. Sectors 0–7 retain the boot record, FSInfo and backups. Sector 8 holds a checksummed decision record with geometry, the changed FAT-sector bitmap, the selected copy’s checksum and up to 23 destination addresses and checksums. Sectors 9–31 hold the corresponding images. A clean header is all zeroes, including on existing Cater disks.

1. Reserve memory and check free space. Write newly allocated file data and zero-filled holes into clusters that the old FAT cannot reach. Stage changed directory sectors and overwritten data sectors in the log. Repeated updates to a sector use the same slot.
2. For an allocation change, publish and flush a prepare record before changing the second FAT. Until commit, the first FAT supplies the original links. Recovery in this state restores the second copy and ignores staged sectors.
3. Flush the second FAT, new data and staged images. Publish and flush the committed header. The second copy now supplies the new links. Operations that leave FAT links unchanged skip the prepare phase.
4. Check every selected source and destination before applying changes. Copy the selected links to the other FAT and replay committed sectors. Flush the device, clear the header and flush again. Replay never overwrites its own sources, so another interruption can restart recovery.

Mount validates geometry before reading the log and checks both FATs and the directory tree after recovery. A nonempty valid log produces a `FAT32 recovery completed` message with `rollback` or `replay`. Invalid records and damaged replay data return `EIO` without authorizing repairs. An I/O failure freezes further transfers through that mount. Cluster exhaustion returns `ENOSPC`. FSInfo hints remain unknown.

The protocol assumes atomic 512-byte sector writes, an exclusive writer and working flush barriers. A move, creation, unlink or resize is one transaction. Growth uses the zero-filled hole write path. Shrinking cuts the chain after the last retained cluster and commits the size and freed suffix together. Regrowth clears the old partial sector before exposing its bytes. Writes and mapping writeback use transactions of at most 4096 payload bytes. A crash can preserve a prefix of a larger operation. Unsynchronized user stores may be lost. Keep backups, and recover interrupted images with a journal-aware kernel before using older releases.

## Offline integrity checks

Run [`fatcheck`](../guides/storage.md#checking-a-data-disk) on an offline `CATER DATA` image. The [host adapter](../../tools/inspect_disk.zig) opens it read-only, checks the size against the supported geometry, takes an in-memory snapshot and verifies a second full read against the original SHA-256. The image limit is 133152 sectors of 512 bytes. Changes detected during the scan give `ImageChanged`. The two reads cannot exclude a concurrent writer, so stop all writers before inspection.

1. The [scanner](../../src/subsystems/vfs/fat_audit.zig) uses the kernel's boot record decoder. It verifies the actual sector count, FAT size and bounds, the optional backup boot record and FSInfo signatures, copies and hint ranges. Free space is counted from the FAT. The hints are advisory.
2. The [journal decoder](../../src/subsystems/vfs/fat_journal.zig) validates the decision, selected FAT digest and, for replay, all destination bounds, uniqueness and payload checksums. A prepared transaction projects selected FAT 1 sectors over FAT 2. A committed transaction projects FAT 2 over FAT 1 and redirects reads of affected home sectors to the logged images. All other sectors come from their original addresses. Mount applies a validated decision to disk. Inspection only reads from this projected view.
3. The scanner compares both projected FATs and walks the directory tree iteratively. It verifies dot links, directory sizes, VFAT sequences across clusters, short aliases and case-insensitive ASCII name uniqueness. Every live cluster records the directory entry that claimed it. A second claim by the same entry is a cycle. A different owner is a cross-link. File chains must match their byte lengths. After the walk, allocated clusters without owners are reported as orphans, even though the kernel can leave these clusters reserved.
4. The first structural error stops the scan. Coordinates are zero-based home sectors, zero-based slots within a sector and FAT cluster numbers. A second location can identify the conflicting entry or mirror. Sector zero represents the root owner. An orphan report includes the total number of unclaimed clusters. Partial counts on corrupt images are diagnostic only.

`--json` writes one object with `image`, `sha256`, `unchanged` and `report`. Use `report.status` for the outcome, `report.problem` for the first error and `report.location` for its coordinates. A pending status means that the projected tree passed inspection while the physical image still needs recovery. A structurally invalid projected tree is reported as corrupt. General FAT32 variants, partitioned images, payload verification against an external manifest and in-place repairs are outside this tool's scope.

## Verification

The fault-injection tests stop before each sector write or flush during eight operations including growth and partial shrink, then interrupt replay again. Each interrupted image is inspected before remount. The host checks that every byte remains unchanged, no device writes occur and the projected decision and free count agree with the real mount. Each remount checks old or new bytes, namespace, parent links and free space. Additional cases corrupt the header, a redo image and a selected FAT sector. All three must fail before any repair writes.

The [QEMU runner](../../tools/qemu_runner.zig) constructs a committed transaction on the temporary data disk after the first guest exits. It blanks the first FAT sector and root sector while retaining the second FAT and a logged root image. The next boot must report replay, verify all saved files and pass the mapping tests. After shutdown the host checks both FAT heads, the restored directory and the cleared header. Offline checks must return `clean`, `replay` and `clean` at the three checkpoints. The staged image must project the same file, directory, long-name, byte and free-cluster counts as before staging. After guest cleanup only the 1031-byte test file remains. Interactive disks never enter this fixture.

`zig build test` covers fragmented directories, aliases, UTF-16 sequences spanning slots, malformed metadata, allocation failures, partial writes and failed flushes on an in-memory disk. Ten mutations include equal-length overwrite and explicit retiming. Each sector or flush interruption must recover the corresponding data, directory membership and dates together. It also tests shell quoting and syntax errors before redirection.

`zig build test-qemu` runs two QEMU processes against the same temporary disk. The first PID 1 writes a three-sector file and a second file in a nested directory. The next PID 1 verifies both payloads, checks the long name in the directory listing, then removes the nested file and its directories. Both boots check that an open file cannot be unlinked through its alias. The launcher requires distinct save and restore markers and successful exits from both processes.

Suite 32 moves a working directory's ancestor from a forked child on both writable mounts. It checks directory aliases, invalid bases, exhausted descriptors, cursor recovery after a failed copy, mount traversal and a working directory longer than a single input path. Suite 33 runs the installed `cp`, `cmp` and `find` binaries. It copies an 8209-byte binary and an empty file, rejects self-copy and a busy replacement, verifies the persisted bytes after replay, then removes the directories. Any leaked staging file prevents the final cleanup.

Suite 34 reserves a 1 GiB range on an empty file, then grows it through live mappings. It exercises file and kernel-copy faults, append, shrink from a forked child, `SIGBUS` isolation, regrowth, insufficient space, `O_TRUNC` and the installed sizing and probing commands. Suite 35 touches 73 pages and checks that 64 translations remain in the primary view. It verifies alias revocation, dirty eviction, reverse traversal, a partial final page and a middle unmap. The second boot reads the saved markers again and removes the file.
