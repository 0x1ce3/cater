# Filesystems and devices

## 1. VFS objects

POSIX file descriptors and native handles can refer to the same open `FileObject`.

- **`Vnode` (`src/subsystems/vfs/vnode.zig`)**: Reference-counted filesystem node exposing a polymorphic `VnodeOps` VTable (`read`, `write`, `append`, `lookup`, `parent`, `rename`, `readdir`, `create`, `mkdir`, `unlink`, `truncate`, `stat`, `asVmo`, `follow`, `readlink`, `open_instance`, `destroy`).
- **`FileObject` (`src/subsystems/vfs/file_object.zig`)**: Embeds `ob.ObjectHeader` with `ObjectType.file`, carrying a retained `*Vnode`, open flags, an atomic byte offset and a [serialized directory cursor](concurrency-and-smp.md#directory-lifetime-and-iteration). Because `FileObject` is a first-class kernel object:
  - When the filesystem supplies `asVmo`, it exports file contents as a `VmObject` (`FileObject.asVmo()`) for private mappings and Cater Native `file_as_vmo`. The `share` operation supplies common frames for [shared mappings](userspace-and-syscalls.md#file-mappings-and-writeback).
  - It can be placed into a process `HandleTable` and transferred across processes over `Channel` IPC with capability rights.
- **`FdTable` vs `HandleTable`**:
  - `FdTable` (`src/subsystems/proc/fd_table.zig`, Rank-3 lock, 64 slots) provides dense lowest-numbered POSIX file descriptors (`0, 1, 2, ...`), `dup`/`dup3`, and `O_CLOEXEC` semantics.
  - `HandleTable` (`src/ob/handle.zig`) preserves 11-bit ABA generation tags and monotonic `Rights` attenuation for native capabilities (`VmObject`, `Channel`, `Process`, `FileObject`).

---

## 2. Mount Topology & Filesystems

The [component walker](../src/subsystems/vfs/mount.zig) starts at the namespace root, a working directory or a [directory descriptor](userspace-and-syscalls.md#directory-descriptors). Each component must exist before the walker can advance through `..`. For example, `missing/../etc` fails with `ENOENT` and `file/..` fails with `ENOTDIR`. A trailing slash requires a directory.

Each procfs link resolves directly to a retained target. The walker follows up to 40 links per path, including intermediate components, and releases the previous vnode after acquiring its successor. `readlinkat` and `AT_SYMLINK_NOFOLLOW` can select the final link. A trailing slash requires a directory target. `O_NOFOLLOW` on a final link returns `ELOOP`, while `O_CREAT | O_EXCL` recognizes an existing link. Filesystem users cannot create arbitrary links.

Boot registers each mounted root and its containing directory. Descending through a mount point selects its root. Directory enumeration uses the mounted inode and type so that a child lookup and a directory entry agree. Ascending from that root returns the containing directory, and `/..` stays at `/`. The boot archive stores immutable names and parent links. RAM directory moves update both under the tree lock. On FAT32 each subdirectory points to its owning record, so opening its parent follows the current record even after a cross-directory move.

| Mountpoint | Implementation | Characteristics |
| :--- | :--- | :--- |
| `/` | `tarfs` (`src/subsystems/vfs/tarfs.zig`) | Read-only USTAR archive backed by Limine `BootModule` (`/boot/initrd.tar`). Parsed via freestanding `std.tar.Iterator` over `std.Io.Reader.fixed` with **zero-copy** payload slices directly into HHDM memory (`fixed_reader.seek`). |
| `/tmp` | `ramfs` (`src/subsystems/vfs/ramfs.zig`) | Writable heap-backed filesystem supporting `create`, `mkdir`, `write`, `truncate`, `readdir`, `rename`, `unlink` and `asVmo`. Rank-3 locks protect the tree and individual file contents. No blocking I/O occurs under these locks. |
| `/dev` | `devfs` (`src/subsystems/vfs/devfs.zig`) | `/dev/null`, `/dev/zero`, `/dev/console`, `/dev/tty`, [pseudoterminals](#pseudoterminal-lifetime), optional [random devices](#8-virtio-entropy) and the optional [hardware clock](userspace-and-syscalls.md#wall-clock-and-deadlines). |
| `/proc` | [`procfs`](../src/subsystems/procfs/mod.zig) | Read-only [process and thread records](userspace-and-syscalls.md#process-inspection), live links and descriptor inspection. |
| `/data` | `fatfs` (`src/subsystems/vfs/fatfs.zig`) | Writable FAT32 volume on an optional VirtIO disk. |
| *(anonymous)* | `pipe` (`src/subsystems/vfs/pipe.zig`) | Connected `(read_file, write_file)` `FileObject` pair backed by a 4 KiB `RingBuffer` and paired `WaitQueue`s under a Rank-4 `IrqSpinLock` (`.ipc_channel < .scheduler_rq`). Delivers immediate EOF when all writers close and `error.BrokenPipe` (`-EPIPE`) when all readers close. |

---

## 3. Deterministic USTAR Initrd Pipeline

1. `build.zig` cross-compiles the standalone userspace applications in the [build manifest](../tools/artifacts.zig) for `riscv64-freestanding-none` (`+m,+a,+c`, `-f,-d,-v,-relax`, without `reserve_x4`) using `user/linker.ld` and `user/lib/crt0.S`.
2. The build also constructs the [Linux fixtures](userspace-and-syscalls.md#dynamic-linux-programs). `tools/mktar.zig` packs `/bin`, `/usr/bin`, `/lib`, `/etc` and the mountpoint directories into `initrd.tar` with `std.tar.Writer` and `mtime = 0`. Only digest-checked programs and the interpreter are extracted from the pinned archives.
3. `tools/mkimage.zig --initrd` places `initrd.tar` at `/boot/initrd.tar` inside the 64 MiB GPT+FAT32 UEFI image alongside `/boot/cater.elf`, `/limine.conf`, and `/EFI/BOOT/BOOTRISCV64.EFI`.
4. Limine v11 loads `/boot/initrd.tar` via `LimineModuleRequest` (`src/boot/limine.zig`), exposing it cleanly through `BootInfo.modules`. `mm/kernel_space.zig` maps all boot modules in HHDM before `vfs.initFromBootInfo` mounts `tarfs`.

---

## 4. PLIC Interrupt-Driven NS16550A Console

- **Discovery & Routing**: `src/drivers/bus/fdt.zig` reads the UART MMIO base and `interrupts` cell (IRQ 10 on QEMU `virt`) from the Flattened Device Tree. After `mm/kernel_space.zig` maps UART and PLIC MMIO ranges, `main.zig` enables NS16550A Receiver Data Available interrupts (`IER.ERBFI = 0x01`) and configures PLIC S-mode context `hart_id * 2 + 1` on the BSP.
- **Interrupt delivery.** `main.zig` claims the PLIC interrupt and passes the [terminal receiver](../src/subsystems/tty/console.zig) to the UART. The [driver](../src/drivers/serial/ns16550a.zig) drains at most 64 bytes per claim. It invokes the callback without holding a device lock. The PLIC handler completes each claim before checking for another interrupt.
- **Input and output.** The serial [line discipline](../src/subsystems/tty/line.zig) owns all received bytes. The controlling alias shares this queue while associated with the serial console. `read` and readiness waits subscribe before checking committed records, mode and timeouts. No reader polls UART hardware directly. The kernel mirrors output to the NS16550A and Flanterm. Userspace writes expand LF to CR LF when both output processing and newline mapping are enabled.
- **Terminal identity.** Device lookup, enumeration and reverse traversal use the same device list. The reverse walk retains the vnode through the [descriptor name query](userspace-and-syscalls.md#terminal-control), including across a concurrent close. A renamed FAT file reports its new path through the original descriptor.

### Pseudoterminal lifetime

[Device opens](../src/subsystems/vfs/mod.zig) can return an instance vnode for one open description. The VFS allocates the file before invoking the device, preserving the descriptor reservation and avoiding an allocation failure after a controlling-session change. The instance retains the path identity for reverse lookup and `fstat`. A second open has independent nonblocking flags. Duplication, fork and [descriptor transfer](userspace-and-syscalls.md#local-socket-pairs) share one description.

[The multiplexer](../src/subsystems/tty/pty.zig) publishes a locked slot in `/dev/pts` when a process opens `/dev/ptmx`. A numbered lookup retains that generation's path inode under the lifecycle lock. The last master close removes the name from lookup and directory listings. A slot becomes reusable only after the last slave and retained path reference are gone. Reallocation creates a new inode. An exhausted pool returns `ENOSPC` for a direct open. musl maps this to `EAGAIN` for `posix_openpt`.

## 5. Persistent storage

### Disk lifecycle

`tools/qemu_runner.zig` attaches the generated EFI image read-only. For interactive runs it reuses `cater-data.img` in the project root. If the file is missing, `tools/mkimage.zig` initializes a 128,990-sector FAT32 volume and publishes it with an atomic link that cannot replace an existing file. This image has a FAT boot sector at LBA 0 and no partition table. Rebuilding or cleaning `zig-out` leaves it intact.

The kernel probes enabled `virtio,mmio` nodes first, then PCI endpoints. It selects the first writable block device that supports flush. An absent device or failed volume check leaves the read-only initrd mountpoint in place. The kernel never formats media.

### Block I/O

`src/drivers/block/device.zig` checks sector numbers against capacity and exposes read, write and flush operations. The [VirtIO specification](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) describes the split ring, MMIO transport and block requests in sections 2.7, 4.2 and 5.2.

`virtio_blk.zig` supports legacy MMIO, modern MMIO and modern PCI on the coherent QEMU platform. Two pinned physical pages hold an eight-entry queue, a request header, a 512-byte bounce buffer and status. Only one request can be outstanding. A rank-1 mutex serializes volume operations and queue access in thread context with interrupts enabled. The HAL orders DMA memory and MMIO writes. The driver polls for completion for up to two seconds. A timeout or invalid completion stops further submissions and keeps the DMA pages pinned to isolate late writes.

### Supported volume

`fat32.zig` validates the boot sector, geometry, both FAT copies and every live chain before mounting. An iterative scan checks the directory tree without consuming a kernel stack frame per level. The scan rejects cycles, shared clusters, invalid parent links, duplicate names or aliases, out-of-range links and chains that disagree with file sizes. The [FAT layout reference](https://elm-chan.org/docs/fat_e.html) covers directory entries and long names.

- **Directories.** The launcher creates a `CATER DATA` volume with 512-byte clusters and an eight-cluster root. Each new subdirectory starts with one cluster containing `.` and `..`. All directories can grow and reuse deleted entries. Metadata stays in memory while the volume is mounted.
- **Names.** `vfat.zig` converts UTF-8 to VFAT UTF-16 slots, associates each sequence with a unique 8.3 alias and verifies slot order, padding and the alias checksum at mount. Directory listings preserve long names and show short-only entries in lowercase. Both names refer to the same inode and open count. ASCII letters match case-insensitively. Other characters match exactly. Each name may occupy up to 128 UTF-8 bytes. Trailing spaces, trailing periods and reserved FAT characters are invalid.
- **Operations.** Files support creation, reads, writes, append, seek, stat, [resizing](userspace-and-syscalls.md#changing-the-file-size) and unlink. Directories support creation, traversal, listing and removal when empty. Removing a nonempty directory returns `ENOTEMPTY`. Removing an open file or open empty directory returns `EBUSY`. A [rename](userspace-and-syscalls.md#moving-files) moves the source record itself. Open descriptors and shared mappings continue to address that record. The volume mutex serializes both parent updates, alias allocation and changes to the moved directory’s `..` link.
- **Compatibility.** M14 reads existing M13 images in place. An M13 kernel expects an eight-cluster root containing only short file entries. Back up the disk before using subdirectories, long names or an expanded root if you need to return to M13.

### File times

[File timestamps](../src/subsystems/vfs/timestamps.zig) distinguish data modification, metadata change, access and optional birth. Filesystem owners serialize a complete pair of [requested times](userspace-and-syscalls.md#file-timestamps). Content changes update modification and change times. Moving a name changes the source record's change time and updates the affected parent directories. Reads use relative access time, updating after a change or after a day. The read-only archive keeps its deterministic zero times.

- [Ramfs](../src/subsystems/vfs/ramfs.zig) stores nanoseconds. The tree lock owns directory times and link changes. The per-node lock owns regular file times. A stat samples these locks separately and reports the later change time. An unlinked open file reports zero links.
- [FAT32](../src/subsystems/vfs/fat_time.zig) uses UTC dates in 1980–2107 and clamps out-of-range values. It stores creation in hundredths of a second, modification in two-second units and access as a date. See the [Linux FAT time conversions](https://github.com/torvalds/linux/blob/master/fs/fat/misc.c). An omitted field keeps its original bytes. An absent or invalid birth date stays unavailable. The root has no short entry, so its times last until unmount. Change time is live in memory and starts from last write after a remount.
- Short-entry dates share the journal transaction with their data or namespace change. Repeated reads within a day need no additional disk writes. A shared mapping updates modification time on dirty writeback. Setting explicit times first drains earlier mapped writes under the volume mutex. Comparing clean pages to disk leaves the timestamps intact.

### Write ordering and failures

The [journal](../src/subsystems/vfs/fat_journal.zig) uses reserved sectors of the unpartitioned `CATER DATA` image. Sectors 0–7 retain the boot record, FSInfo and backups. Sector 8 holds a checksummed decision record with geometry, the changed FAT-sector bitmap, the selected copy’s checksum and up to 23 destination addresses and checksums. Sectors 9–31 hold the corresponding images. A clean header is all zeroes, including on existing Cater disks.

1. Reserve memory and check free space. Write newly allocated file data and zero-filled holes into clusters that the old FAT cannot reach. Stage changed directory sectors and overwritten data sectors in the log. Repeated updates to a sector use the same slot.
2. For an allocation change, publish and flush a prepare record before changing the second FAT. Until commit, the first FAT supplies the original links. Recovery in this state restores the second copy and ignores staged sectors.
3. Flush the second FAT, new data and staged images. Publish and flush the committed header. The second copy now supplies the new links. Operations that leave FAT links unchanged skip the prepare phase.
4. Check every selected source and destination before applying changes. Copy the selected links to the other FAT and replay committed sectors. Flush the device, clear the header and flush again. Replay never overwrites its own sources, so another interruption can restart recovery.

Mount validates geometry before reading the log and checks both FATs and the directory tree after recovery. A nonempty valid log produces a `FAT32 recovery completed` message with `rollback` or `replay`. Invalid records and damaged replay data return `EIO` without authorizing repairs. An I/O failure freezes further transfers through that mount. Cluster exhaustion returns `ENOSPC`. FSInfo hints remain unknown.

The protocol assumes atomic 512-byte sector writes, an exclusive writer and working flush barriers. A move, creation, unlink or resize is one transaction. Growth uses the zero-filled hole write path. Shrinking cuts the chain after the last retained cluster and commits the size and freed suffix together. Regrowth clears the old partial sector before exposing its bytes. Writes and mapping writeback use transactions of at most 4096 payload bytes. A crash can preserve a prefix of a larger operation. Unsynchronized user stores may be lost. Keep backups, and recover interrupted images with a journal-aware kernel before using older releases.

### Offline integrity checks

Run [`fatcheck`](../README.md#checking-a-data-disk) on an offline `CATER DATA` image. The [host adapter](../tools/inspect_disk.zig) opens it read-only, checks the size against the supported geometry, takes an in-memory snapshot and verifies a second full read against the original SHA-256. The image limit is 133152 sectors of 512 bytes. Changes detected during the scan give `ImageChanged`. The two reads cannot exclude a concurrent writer, so stop all writers before inspection.

1. The [scanner](../src/fat_check.zig) uses the kernel's boot record decoder. It verifies the actual sector count, FAT size and bounds, the optional backup boot record and FSInfo signatures, copies and hint ranges. Free space is counted from the FAT. The hints are advisory.
2. The [journal decoder](../src/subsystems/vfs/fat_journal.zig) validates the decision, selected FAT digest and, for replay, all destination bounds, uniqueness and payload checksums. A prepared transaction projects selected FAT 1 sectors over FAT 2. A committed transaction projects FAT 2 over FAT 1 and redirects reads of affected home sectors to the logged images. All other sectors come from their original addresses. Mount applies a validated decision to disk. Inspection only reads from this projected view.
3. The scanner compares both projected FATs and walks the directory tree iteratively. It verifies dot links, directory sizes, VFAT sequences across clusters, short aliases and case-insensitive ASCII name uniqueness. Every live cluster records the directory entry that claimed it. A second claim by the same entry is a cycle. A different owner is a cross-link. File chains must match their byte lengths. After the walk, allocated clusters without owners are reported as orphans, even though the kernel can leave these clusters reserved.
4. The first structural error stops the scan. Coordinates are zero-based home sectors, zero-based slots within a sector and FAT cluster numbers. A second location can identify the conflicting entry or mirror. Sector zero represents the root owner. An orphan report includes the total number of unclaimed clusters. Partial counts on corrupt images are diagnostic only.

`--json` writes one object with `image`, `sha256`, `unchanged` and `report`. Use `report.status` for the outcome, `report.problem` for the first error and `report.location` for its coordinates. A pending status means that the projected tree passed inspection while the physical image still needs recovery. A structurally invalid projected tree is reported as corrupt. General FAT32 variants, partitioned images, payload verification against an external manifest and in-place repairs are outside this tool's scope.

### Verification

The fault-injection tests stop before each sector write or flush during eight operations including growth and partial shrink, then interrupt replay again. Each interrupted image is inspected before remount. The host checks that every byte remains unchanged, no device writes occur and the projected decision and free count agree with the real mount. Each remount checks old or new bytes, namespace, parent links and free space. Additional cases corrupt the header, a redo image and a selected FAT sector. All three must fail before any repair writes.

The [QEMU runner](../tools/qemu_runner.zig) constructs a committed transaction on the temporary data disk after the first guest exits. It blanks the first FAT sector and root sector while retaining the second FAT and a logged root image. The next boot must report replay, verify all saved files and pass the mapping tests. After shutdown the host checks both FAT heads, the restored directory and the cleared header. Offline checks must return `clean`, `replay` and `clean` at the three checkpoints. The staged image must project the same file, directory, long-name, byte and free-cluster counts as before staging. After guest cleanup only the 1031-byte test file remains. Interactive disks never enter this fixture.

`zig build test` covers fragmented directories, aliases, UTF-16 sequences spanning slots, malformed metadata, allocation failures, partial writes and failed flushes on an in-memory disk. Ten mutations include equal-length overwrite and explicit retiming. Each sector or flush interruption must recover the corresponding data, directory membership and dates together. It also tests shell quoting and syntax errors before redirection.

`zig build test-qemu` runs two QEMU processes against the same temporary disk. The first PID 1 writes a three-sector file and a second file in a nested directory. The next PID 1 verifies both payloads, checks the long name in the directory listing, then removes the nested file and its directories. Both boots check that an open file cannot be unlinked through its alias. The launcher requires distinct save and restore markers and successful exits from both processes.

Suite 32 moves a working directory's ancestor from a forked child on both writable mounts. It checks directory aliases, invalid bases, exhausted descriptors, cursor recovery after a failed copy, mount traversal and a working directory longer than a single input path. Suite 33 runs the installed `cp`, `cmp` and `find` binaries. It copies an 8209-byte binary and an empty file, rejects self-copy and a busy replacement, verifies the persisted bytes after replay, then removes the directories. Any leaked staging file prevents the final cleanup.

Suite 34 reserves a 1 GiB range on an empty file, then grows it through live mappings. It exercises file and kernel-copy faults, append, shrink from a forked child, `SIGBUS` isolation, regrowth, insufficient space, `O_TRUNC` and the installed sizing and probing commands. Suite 35 touches 73 pages and checks that 64 translations remain in the primary view. It verifies alias revocation, dirty eviction, reverse traversal, a partial final page and a middle unmap. The second boot reads the saved markers again and removes the file.

## 6. Networking

The QEMU launcher attaches `virtio-net-device` or `virtio-net-pci` to a [user-mode network](https://www.qemu.org/docs/master/system/devices/net.html#using-the-user-mode-network-stack). It needs no TAP interface, bridge or host port forwarding. The kernel reads the MAC from the device and negotiates an IPv4 lease while IPv6 discovery runs independently. The default QEMU setup supplies `10.0.2.15/24`, gateway `10.0.2.2` and resolver `10.0.2.3`. The guest can still boot without a NIC.

### Device and interrupt ownership

`src/drivers/bus/virtio.zig` supplies both the block and network drivers with feature negotiation, queue setup and DMA ordering. The network driver follows [VirtIO 1.2 section 5.1](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html). It negotiates the MAC feature, disables offloads and uses separate descriptors for the header and Ethernet frame. The legacy header spans 10 bytes and the modern header spans 12 bytes.

Each NIC owns two eight-entry split queues in pinned memory. Four receive buffers stay posted. The PLIC handler acknowledges completions and signals a rank-4 wait queue. A worker copies received frames, returns descriptors and handles up to 16 packets per pass. A rank-1 mutex serializes protocol state and DMA submission. TX uses one synchronous request at a time with a 100 ms timeout. Invalid completions or TX timeouts disable transfers and leave DMA memory pinned.

The BSP publishes the inventory and enables each interrupt before signaling the workers. Until an IPv4 address is assigned, the protocol timer acknowledges any pending device notification once per second and asks the worker to check its receive ring. This can recover a queued DHCP reply after a missed wakeup. Only the hardware interrupt path increments the IRQ counter. Once configured, reception relies on interrupts.

### Multiple Ethernet links

[Boot discovery](../src/main.zig) collects up to four usable MMIO or PCI network devices. The [network service](../src/subsystems/net/mod.zig) sorts them by MAC, then publishes an immutable array with release ordering. Unique MAC addresses give the same names across bus scan orders. The first hardware slot keeps index 1, `lo` keeps 2 and further slots use 3 through 5. The IRQ dispatcher acquires the published inventory and acknowledges **every** device wired to the pending source. On shared INTx, an IRQ count measures dispatches to the device, including wakeups with an empty ring. Each receive worker drains only its own ring.

Every [link](../src/subsystems/net/status.zig) has independent DHCP state, an ARP cache, IPv6 address lifetimes and neighbor discovery, IGMP and MLD report timers, counters and frame buffers. The first stack also handles loopback, with a software-only timer when no NIC is present. One sleepable network mutex protects route selection, the per-link stacks and the shared socket and flow tables. The IRQ handler never takes it. Poll waits, formatting, address copyout and data transfer to userspace run outside it.

[Route selection](../src/subsystems/net/route.zig) restricts candidates by device, source and scope before ranking exact address ownership, matching prefixes and gateways. Equal scores preserve slot order. A connected flow keeps its chosen link, including during neighbor resolution, retransmission and address expiry. Receive lookup includes that link, so overlapping ports can serve different adapters. A wildcard port spans all links unless the application selects a device. The UDP, listener and TCP limits apply per family across the machine. Local traffic to a NIC address retains that interface for packet information even though it bypasses DMA.

The [launcher](../tools/qemu_runner.zig) creates separate [QEMU user networks](https://www.qemu.org/docs/master/system/invocation.html#hxtool-5) for `-Dnet-links=2` through `4`. [Try the guest commands](../README.md#multiple-network-interfaces). Discovery ends at boot. Address and route inspection are read-only. There is no forwarding or network namespace isolation.

### IPv4 loopback

The [network service](../src/subsystems/net/mod.zig) publishes `lo` at boot, including when the machine has no Ethernet device. The [local routes](../src/subsystems/net/ip_address.zig) include `127.0.0.1` through `127.255.255.254` and the guest's current DHCP addresses. A change of lease preserves connections and final ACK records between loopback addresses. The network and broadcast ends of `127/8` are reserved. Ethernet input rejects a loopback source or destination, following the [IPv4 loopback rule](https://www.rfc-editor.org/rfc/rfc1122.html#section-3.2.1.3).

Under the interface mutex, the [IPv4 stack](../src/subsystems/net/ipv4.zig) processes local packets before any DMA submission. A local request and its replies alternate between the two existing frame buffers. Each chain stops after at most 16 packets. Local and external packets share checksum validation, UDP queuing, TCP flow lookup and readiness notifications. Only external traffic can reach DHCP. A closed local UDP port generates an ICMP refusal with the original IP and UDP headers. Queue overflow uses the receiving socket's drop counters instead.

The packet counters on `lo` count each request, reply and ACK once. Byte counts include IP headers and exclude Ethernet headers and padding. `dropped` counts traffic blocked by the local routing guard and overlong reply chains. [Hardware counters](userspace-and-syscalls.md#local-ipv4-addresses) cover the NIC separately. One local TCP pair occupies two flow slots. A listener has its own binding and retains only unaccepted children.

### IPv6 discovery and routing

[IPv6 input](../src/subsystems/net/ipv6.zig) shares the device, interface mutex, clock and two reusable frame buffers with IPv4. An IPv6 packet addressed to `::1` or an assigned unicast address takes the local route. A local echo reply or port error uses the other buffer without recursively locking the interface. With no NIC, `::1` and multicast on `lo` remain available. Ethernet input cannot claim a local source, inject loopback traffic or use a mapped IPv4 address.

[Stateless configuration](../src/subsystems/net/autoconf.zig) derives a link-local address from the device MAC, joins the solicited-node group and sends a [duplicate address probe](https://www.rfc-editor.org/rfc/rfc4862.html#section-5.4). A tentative address cannot be bound or selected as a source. Successful detection starts router solicitation. The first eligible autonomous /64 supplies one additional address, subject to its own duplicate check and the [two-hour lifetime rule](https://www.rfc-editor.org/rfc/rfc4862.html#section-5.5.3). An address can be deprecated before expiry. An on-link prefix, one default router and one [advertised resolver](https://www.rfc-editor.org/rfc/rfc8106.html#section-5.1) expire independently. The link accepts advertised MTUs from 1280 to 1500.

Each on-link destination or router uses one of 16 [neighbor entries](../src/subsystems/net/neighbor.zig). Concurrent users share a pending solicitation. An ordinary advertisement without a corresponding lookup cannot create a mapping. Stale mappings remain usable during the five-second delay and subsequent unicast probes. After three unanswered attempts the entry records failure for one second. [Neighbor Discovery](https://www.rfc-editor.org/rfc/rfc4861.html) requires a hop limit of 255. Router advertisements also need a link-local source and valid option lengths.

The [wire parser](../src/subsystems/net/ipv6_wire.zig) bounds the payload to one [IPv6 Ethernet frame](https://www.rfc-editor.org/rfc/rfc2464.html), accepts a short chain of Hop-by-Hop and Destination Options and verifies upper-layer checksums before delivery. Fragmentation, routing headers, forwarding, DHCPv6 and privacy addresses are outside this implementation. Closed UDP ports return an [ICMPv6](https://www.rfc-editor.org/rfc/rfc4443.html) error with up to 1232 bytes of the triggering packet. Ethernet responses have eight initial credits and regain one every 125 ms. Local errors use a separate delivery path.

[MLDv1](../src/subsystems/net/mld.zig) and IGMP share [per-group timers](../src/subsystems/net/group_timers.zig). Each distinct Ethernet group gets a single listener record. Reports have a hop limit of one and a Router Alert. A [report during duplicate detection](https://www.rfc-editor.org/rfc/rfc3590.html) can use the unspecified source. General and group-specific [queries](https://www.rfc-editor.org/rfc/rfc2710.html) shorten deadlines. Hearing another listener suppresses a pending report. Only the last reporter sends Done when the final local listener goes away. Interface-local groups and `ff02::1` produce no reports.

### Packet handling

- The [DHCP client](../src/subsystems/net/dhcp.zig) sends DISCOVER and REQUEST from UDP port 68. It checks transaction ID, hardware address, server identifier, option bounds, mask and router before installing an ACK. A timer thread handles retries, unicast renewal, broadcast rebinding and expiry. A NAK or expiry removes the route and starts discovery again. See [RFC 2131](https://www.rfc-editor.org/rfc/rfc2131.html) and [RFC 2132](https://www.rfc-editor.org/rfc/rfc2132.html).
- `netinfo` reports MAC, address, prefix, gateway, DNS server, remaining lease time and RX/TX/IRQ counters. The Ethernet address stays zero until the first valid lease.
- `ping` defaults to the virtual gateway. It also accepts a dotted address or hostname. For external traffic, the service resolves the on-link destination or gateway with ARP and caches one next hop for 60 seconds. The timeout includes ARP. The reported RTT starts at ICMP transmission. External ICMP replies depend on host networking.
- The receive worker independently answers ARP and IPv4 echo requests. It checks lengths, addresses and checksums and drops fragments and IPv4 options except Router Alert on IGMP. Echo replies must match the source, identifier, sequence and timestamp.
- [UDP](https://www.rfc-editor.org/rfc/rfc768.html) uses a 1500-byte IP MTU, leaving 1472 bytes per datagram. Transmit checksums include the IPv4 pseudo-header. Incoming nonzero checksums are validated. The [native API](userspace-and-syscalls.md) matches both ports and the remote address. One native IPv4 ICMP or UDP exchange can be pending per link. DHCP uses a separate state machine.
- The [userspace resolver](../user/lib/resolver.zig) requests A or [AAAA](https://www.rfc-editor.org/rfc/rfc3596.html) records. The [wire codec](../user/lib/dns.zig) checks the record type and address length. It verifies the transaction, question and answer owner, follows bounded compression pointers and accepts up to eight CNAME hops in the same response. A connected UDP socket filters the source. When a matching question has the truncation flag, the resolver retries the original query once over TCP to the same server and port. It reads the two-byte length and complete response across partial reads, accepting up to 4096 bytes. See [RFC 1035](https://www.rfc-editor.org/rfc/rfc1035.html) and [RFC 7766](https://www.rfc-editor.org/rfc/rfc7766.html).

### UDP sockets

Each [datagram socket](userspace-and-syscalls.md#ipv4-datagram-sockets) can own one entry in the [UDP port table](../src/subsystems/net/udp.zig). The interface supports up to 16 UDP bindings. Ephemeral allocation cycles through 49152–65535 and skips bound ports and a pending native query. The receive worker checks the destination address, length and checksum before routing traffic. DHCP retains port 68. A native query receives only a matching reply. Other traffic goes to the bound port, with an additional address check for a specific local bind.

Each endpoint holds four complete datagrams in arrival order. Each slot retains the destination, TTL, type of service, arrival time and queue overflow count for [UDP control messages](userspace-and-syscalls.md#udp-control-messages). A full queue drops new arrivals. The overflow counter records queue pressure separately from the general drop count. One reader reserves the head while copying data and the source address outside the interface mutex. Only a successful consuming read advances the queue. Final file release publishes an atomic flag. The network timer or the next bind reclaims the endpoint under the interface mutex, so an immediate rebind can reuse the port.

A local route or cached next hop allows socket sends during a native exchange. A blocking send with a cache miss uses the shared probe slot until ARP completes and can return `EBUSY` if another operation owns it. A [nonblocking send](userspace-and-syscalls.md#ipv4-datagram-sockets) reserves only a next-hop address and retry deadline in its own endpoint. It returns `EAGAIN`. The caller retains the payload and can retry after a matching ARP response or a one-second retry interval. The DNS resolver checks the transaction ID before parsing the answer.

A [connected UDP endpoint](userspace-and-syscalls.md#connected-udp) filters source address and port before reserving queue space. The interface mutex serializes peer changes with reception. During user copy, a reservation pins the head until payload, address, control records, flags and any batch length have been delivered. The peer, local port, shutdown state and error notifications are shared by descriptor aliases.

For a direct ICMP port-unreachable reply the stack checks the ICMP checksum, quoted IPv4 header and addresses, then compares the quoted UDP header with the latest send to the current peer. A matching quote raises a single `ECONNREFUSED` notification and consumes the stored header. A peer change clears the match. This handles a limited subset of asynchronous errors and does not provide an extended error queue.

### IPv4 group delivery

[Group routing](../src/subsystems/net/ip_group.zig) recognizes limited broadcast, directed broadcast on the leased subnet and multicast. It maps the low 23 bits of multicast addresses to `01:00:5e` destinations following [RFC 1112](https://www.rfc-editor.org/rfc/rfc1112.html). The receiver checks the IPv4 destination as well as the Ethernet address because 32 groups can share one MAC. These paths bypass ARP and never generate unicast port errors. Broadcast is copied locally and requires a lease to transmit. Multicast loopback follows the sending socket's flag. Loopback-interface traffic and TTL zero stay inside the guest.

The [port table](../src/subsystems/net/udp.zig) tracks up to 16 sockets with a port or a subscription. Each socket holds eight group/interface pairs. Membership in `224.0.0.1` is implicit at interface level. Other groups require a local subscriber on the receiving interface. The worker filters by port, destination binding, [membership policy](userspace-and-syscalls.md#broadcast-and-multicast) and connected peer. Each matching receiver has its own queue. An overflow at one socket does not affect another. Unicast prefers a matching connected peer, then a specific bind, then the most recent bind. A quoted ICMP port error follows the sender's binding generation, local address, peer and last UDP header. A delayed ARP request stores a generation in place of a retained socket pointer.

The [IGMPv2 host](../src/subsystems/net/igmp.zig) reconciles Ethernet memberships under the interface mutex on protocol timer ticks. It sends a report on joining and schedules a repeat. A query shortens pending deadlines, another host's report suppresses the local reply and the last reporter sends a leave to `224.0.0.2` when its last subscription goes away. It recognizes older queriers and switches to v1 reports for 400 seconds. Reports use TTL 1 and the IPv4 Router Alert option. See [RFC 2236](https://www.rfc-editor.org/rfc/rfc2236.html). Very brief memberships can start and end between ticks. Source-specific subscriptions, IGMPv3 and multicast forwarding are outside this implementation.

### TCP client

The [IPv4](../src/subsystems/net/ipv4.zig) and [IPv6](../src/subsystems/net/ipv6.zig) stacks each own a [connection table](../src/subsystems/net/tcp_table.zig) with up to 16 TCP flows, including active opens, inbound handshakes, accepted connections and deferred closes. Each entry stores the local address and link-layer peer alongside a separate [TCP state machine](../src/subsystems/net/tcp.zig). Incoming segments must match both addresses and both ports and pass header and checksum validation. Lease changes and loss of a source address invalidate affected streams. An active IPv6 open resolves the selected neighbor or router before sending a SYN. A passive open pins the ingress MAC for replies. A failed open detaches only its own entry.

Automatic port selection rotates through 49152–65535 and skips bound ports, active flows and unexpired close records. Port allocation leaves ICMP sequence numbers untouched. A single ARP response can resolve multiple handshakes and a native probe. The receive worker emits one immediate frame and the timer starts any remaining resolved handshakes. Each timer pass services every flow independently, including timeouts and final reference cleanup.

Each connection owns a 16 KiB send ring and a 12 KiB receive ring. At MTU 1500 a SYN advertises a maximum segment size (MSS) of 1460 bytes for IPv4 or 1440 bytes for IPv6. For an advertised IPv6 MTU of 1400 it offers 1340 bytes. A SYN without an MSS option uses the [TCP default](https://www.rfc-editor.org/rfc/rfc9293.html#section-3.7.1) of 536 bytes for IPv4 or 1220 bytes for IPv6. A smaller link MTU can reduce a negotiated limit. Each new segment fits the negotiated MSS, the remaining peer window, the congestion window and free send space. The sender indexes retained bytes by sequence number, so partial cumulative acknowledgments release just the acknowledged prefix even at sequence wrap. With a closed window and no outstanding data, a probe at `SND.NXT - 1` asks the peer to repeat a lost window update. A pending FIN waits for both data acknowledgment and one byte of window credit.

The congestion window starts at four peer segments or one after a retransmitted handshake. Slow start adds up to one MSS per advancing ACK. Congestion avoidance adds one MSS per window of acknowledged bytes. Three duplicate ACKs trigger fast retransmission and recovery. The threshold falls to half the flight size with a two-MSS floor. A partial ACK repairs the next hole in the same flight. On a timeout the sender returns to one MSS and uses advancing ACKs to recover consecutive losses.

The timer tracks the oldest unacknowledged byte. Appending data leaves that deadline unchanged. It starts at one second, estimates smoothed round-trip time and variation from unambiguous ACKs and doubles the interval on timeout. Cater clamps the interval to 200 ms–4 s, samples deadlines every 50 ms and fails after seven seconds without acknowledgment progress on outstanding data. These bounds are local policy. See [TCP](https://www.rfc-editor.org/rfc/rfc9293.html) and the [retransmission timer](https://www.rfc-editor.org/rfc/rfc6298.html) for protocol background.

On receive, an in-order segment normally needs at most two copies across a ring boundary. A 1536-byte bitmap marks physical slots holding out-of-order data. The first copy of each byte wins. A gap holds back delivery and the cumulative ACK, including an out-of-order FIN. Filling the gap releases the entire contiguous prefix. Consuming data advances the ring head and advertises the newly available space. Duplicate data, overlap and out-of-window tails cannot overwrite an unread prefix.

The network mutex protects transitions. Callers release it during waits and usercopy. A retained [native handle](userspace-and-syscalls.md#tcp-stream-handles) or [socket file](userspace-and-syscalls.md#ipv4-stream-sockets) pins the receive buffer during a read. Its final release publishes an atomic flag so even a non-sleepable context can drop a reference. The network timer or the next connect performs cleanup under the mutex. An unread stream is reset on abandonment. Clean shutdown handles either FIN order. Up to 32 recent connections retain final ACK information for 120 seconds to answer duplicate FINs.

An anonymous [socket vnode](../src/subsystems/net/socket.zig) owns a stream after `accept` or a successful `connect`. A nonblocking active open publishes its stream as soon as resolution starts. The timer can release a cancelled open before a MAC address is known. The socket spinlock protects the connection attempt and publication of the stream pointer. The caller drops it before waiting on the network. The VFS file reference keeps the stream alive across descriptor duplication, process inheritance and blocking calls. A read reserves a prefix until usercopy succeeds. A concurrent `SHUT_RD` clears the logical queue and acknowledges future data without overwriting that prefix.

Run [`netstat`](userspace-and-syscalls.md#network-diagnostics) to inspect listener queues, TCP state, queued bytes and bound UDP ports. Use `netstat -t` or `netstat -6t` for per-flow timing and loss counters and [`tcp`](../README.md#tcp-transfers) to transfer a file or measure concurrent streams. The stack uses cumulative ACKs and fixed buffers. It does not negotiate SACK, window scaling or timestamps. `httpget` uses a blocking socket and prints a raw HTTP/1.0 response over a single connection. It does not implement TLS, redirect following or content decoding.

### TCP servers

The [listener API](userspace-and-syscalls.md#tcp-listeners) reserves local ports independently of active flow slots. A validated SYN matching an open port allocates one stream and consumes one backlog entry. The [TCP state machine](../src/subsystems/net/tcp.zig) retains the original SYN-ACK for retransmission. A duplicate SYN reuses the same flow. The final ACK must match both sequence numbers before the flow joins the ready queue. That ACK may carry application data or FIN. See [RFC 9293](https://www.rfc-editor.org/rfc/rfc9293.html) for TCP state transitions.

Half-open and ready connections share the backlog. A full backlog or flow table drops new SYNs so the peer can retry. A valid SYN to a closed port elicits a reset. The interface mutex protects lookup, queue order and ownership transfer. The timer reclaims failed handshakes. Until `accept` succeeds, the interface owns the child. Acceptance detaches it from the listener and transfers a retained stream to the new file. The last listener close publishes a flag. The timer or a new bind resets unaccepted children and frees the binding without taking a sleepable lock on the close path.

[`echod`](../user/apps/echod.zig) uses one [`epoll` loop](userspace-and-syscalls.md#event-descriptors) to handle up to eight clients. It stops polling the listener while all eight slots are occupied. Each slot holds a 2048-byte buffer and a 30-second idle deadline. A short write switches that slot to write interest until the unsent suffix drains. A client that stops reading cannot block the others. The optional connection count closes the listener after the last accept and lets active clients finish.

[`muxd`](../user/apps/muxd.zig) runs the [same event loop](../user/apps/echo_loop.zig) with UDP and stdin enabled. The loop services each ready connection once per pass. Each family retains one datagram and the addressed local interface across ARP or NDP retries, including an empty payload. With `--dual` there are two TCP listeners and two UDP sockets. Listener priority rotates after each admission to share the eight client slots. A pipe or serial `q` stops admission and drains active streams. See the [two-port example](../README.md#mixed-tcp-and-udp-server).

The network worker signals the affected flow on handshake completion, changes to cumulative ACKs or receive sequence, available write credit, FIN or an error. A newly queued child wakes the listener. A full UDP queue or a filtered packet leaves readers asleep. ARP resolution and retry expiry restore UDP send interest. A lease change or permanent device error invalidates all interface waits. The [wait protocol](concurrency-and-smp.md#io-waits-and-deadlines) also covers native requests, pipes and the UART receive interrupt.

`echod --fork` selects the blocking version. Each worker closes its inherited listener and echoes binary input until EOF or a 30-second receive timeout. The parent closes its copy of each accepted descriptor and reaps up to eight workers.

### Network tests

`zig build test-ipv6` runs a private [IPv6 peer](../tools/ipv6_link.zig) using a temporary disk and loopback UDP as a cable. It supplies IPv4 DHCP alongside an IPv6 router and an on-link host with distinct MAC addresses. It verifies both duplicate checks, a /64 prefix, MTU 1400, an RDNSS address, echo, neighbor resolution and retry exhaustion, hop limits, traffic classes and checksums. Each [musl client](../user/linux/ipv6.c) exercises a 1352-byte payload at the advertised limit, rejects the next size and checks that a zero-checksum response is ignored. The peer checks both kinds of MLD query, group traffic and the last leave. Add `-Dvirtio-pci=true` to repeat on PCI.

The [independent stream peer](../tools/ipv6_stream.zig) answers A queries over IPv6 and truncates AAAA replies to force a same-server TCP retry. The routed HTTP service checks both forms of the Host header. Each musl runtime opens a nonblocking connection, ignores a corrupt SYN-ACK, retries the original sequence and verifies 4333 bytes across a sequence wrap. One peer omits its MSS and the other advertises 701 bytes. A UDP control datagram triggers an inbound SYN. The peer carries data and FIN on the final handshake ACK, checks the guest's reply and probes a closed port for a reset. Both clients also check failed resolution and `SO_ERROR`. The last `netstat -6t` must show no active streams.

`zig build test-links` boots two Ethernet devices on independent IPv4 and IPv6 networks. Both [musl clients](../user/linux/links.c) wait for leases and DAD, compare interface ioctls with local records, share ports on distinct devices, round-trip packet information, check multicast isolation and exchange concurrent TCP and UDP traffic with host loopback peers. The test also checks BusyBox output and selected gateway probes. With `-Dvirtio-pci=true`, the first device sits on the root bus and the second behind a bridge. Both must use IRQ 33.

`zig build test-groups` boots a regular interactive image with a temporary data disk. QEMU encapsulates Ethernet frames in UDP between two ephemeral ports on host loopback. An [independent peer](../tools/group_link.zig) leases `192.0.2.42/24` and verifies IPv4, IGMP and UDP lengths and checksums, Ethernet addresses, TTLs, both kinds of broadcast and the join, query, report and leave sequence. Both musl clients check received payloads, source ports, interface and original destination. The runner also checks the diagnostic totals and clean shutdown. Add `-Dvirtio-pci=true` to exercise PCI.

`zig build test` covers malformed frames, checksums, wrong endpoints, stale responses, DHCP transitions and DNS parsing. `zig build test-qemu` uses MMIO v1 then v2, or direct then bridged PCI with `-Dvirtio-pci=true`. The two boots must obtain `10.0.2.15/24` and `10.42.1.42/16` respectively. Each checks ten gateway echoes, ring wraparound, interrupts and invalid user pointers.

The test runner binds UDP and TCP on `127.0.0.1:53535` and a second UDP service on `127.0.0.1:53536`. It forwards host loopback TCP port 53536 to guest TCP port 2222 and UDP port 53537 to guest UDP port 2223 at each lease address. Run these tests sequentially on a host. The guest queries `cater.test` through the virtual gateway and must receive `192.0.2.17`. This exercises DNS over the actual VirtIO path without a public resolver. Interactive lookups use port 53 on the DHCP-provided server.

The TCP fixture verifies a 3001-byte request, waits for EOF and sends two copies back. The guest checks all 6002 bytes across receive-window updates, including a failed usercopy retry. Additional connections exercise last-handle cleanup, peer-first FIN and slot reuse. Host tests cover dropped SYN and data acknowledgments, retransmission deadlines, reset handling, malformed segments, sequence wraparound, checksum rejection, route changes and duplicate FINs.

The twelfth user suite opens a socket and forks. The child sends `FORK`, replaces its image and sends `EXEC` through a surviving duplicate. The server checks that 5000 payload bytes arrive before `DONE` despite a short `writev`. It waits for FIN before replying. The parent retries a read across an unmapped page, verifies the full reply and reuses the released descriptor for a second connection. This also exercises descriptor exhaustion, close-on-exec and independent shutdown of both directions.

The thirteenth suite sends two DNS questions before reading either reply. It verifies separate queues, the source address and port, truncation, peeking, retry after copy faults, native query coexistence and port reuse across `dup` and `close`. The same fixture echoes empty and 1472-byte datagrams. The suite also fills the port table and retries a failed bind after freeing one entry.

The fourteenth suite races opens from two processes, then runs native TCP, POSIX TCP, UDP and ICMP together. One peer sends 16384 bytes to a 12288-byte receive window. The guest lets less than one full segment of space remain, runs `netstat` and `netstat -t`, checks snapshot bounds and user faults, and verifies that a different socket can time out and recover. It then verifies every byte of the stalled transfer. A deterministic host test fills the window completely and checks retransmission and timeout isolation.

The fifteenth suite fills all 16 TCP slots to the same server, checks unique source ports, rejects a seventeenth connection through both ABIs and retries after releasing a middle slot. Each connection must return its own tag. The guest waits for deferred cleanup and verifies an empty endpoint snapshot.

The sixteenth suite checks the listener backlog, aliases, accept timeout, descriptor exhaustion, peer addresses, close with queued children and port reuse. The host opens two forwarded connections after the guest signals readiness. The seventeenth suite runs `/bin/echod --fork 2222 2` four times to exercise [child exit and stack reuse](concurrency-and-smp.md#3-preemptive-kernel-thread-scheduler-srckesched). The host requires the second client's complete echo before sending EOF on the first. It compares all 6145 binary bytes on the first stream and checks for clean EOF. Host unit tests cover backlog overflow, duplicate SYNs, retransmission, timeout, reset and out-of-order handshake completion.

The eighteenth suite covers per-descriptor flags, pipe capacity and EOF, timeout duration, invalid descriptors and read-only result buffers. The nineteenth suite starts and cancels a TCP open on an unused address on the guest subnet. A second open times out and reports `SO_ERROR` once, even after a failed user copy. A successful connection transfers 3001 bytes using nonblocking writes and verifies 6002 reply bytes after shutdown. A mixed 64-entry poll includes an empty UDP datagram, a file, the console and a pipe.

The twentieth suite runs `/bin/echod 2222 3`. The host holds the first connection idle until two later clients finish, then verifies that the first can still exchange data. The 8193-byte binary transfer spans several receive windows. Both echo modes must exit cleanly and release their sockets.

Suites 21 and 22 switch peers across `dup` and `fork`, verify that an override reply from the wrong port is discarded, and check the peer and drop count in `netstat`. They cover disconnect, rebind, shutdown, empty packets, multiple vectors and retry after a failed receive copy.

Suites 23 and 24 launch [`udpechod`](../user/apps/udpechod.zig) and [`udp`](../user/apps/udp.zig). Two host sockets take turns sending binary packets through the forwarding rule. A truncated `large.test` reply forces TCP fallback. The fixture splits the length prefix and places the answer after a 1600-byte record. The guest also checks the client's stdout through a pipe. Suite 25 checks batch byte counts, a zero-length packet in the middle, deadlines, partial completion and resuming after an invalid vector.

Suite 26 sends the 1031-byte FAT32 test file through [`tcp`](../user/apps/tcp.zig), compares its binary echo with the file and runs four simultaneous full-duplex streams. Each connection sends and checks 65539 deterministic bytes. The [runner](../tools/qemu_runner.zig) requires the exact totals, EOF, cleanup and a peak flight above 1460 bytes. Throughput is measured against the guest monotonic clock, with no minimum speed. The interactive host peer uses the same echo loop on a separate loopback port.

Suite 27 measures a quiet 120 ms wait over 64 entries, including the console, pipe aliases and a UDP socket. It writes to a different pipe during the wait and requires exactly two scans, one sleep, one timeout and no notification wakeups. It then checks data and final close through aliases, shared socket shutdown and a fresh deadline. Kernel suite 3 forces a notification between registration and parking.

Suite 28 tests stream vector faults, failed metadata copies, peeking through an alias, per-call flags, batched sends and receives, a short final send and EOF. Suite 29 launches `muxd` with pipe input. The host withholds reads from a 131075-byte upload until a second TCP client and three UDP packets from two peers have completed. It compares both streams byte for byte before the guest sends the quit command and verifies cleanup.

Run `zig test src/subsystems/net/tcp.zig` for deterministic transport tests. A paired active and passive connection loses its first segment and receives segments four, two and three in that order across the sequence boundary. Other cases cover an entire lost burst, a second hole during recovery, RTT sampling after retransmission, zero-window probes, overlapping data, a deferred FIN and a pinned read across shutdown. They use explicit timestamps and require no host packet filters.

## 7. PCIe and VirtIO-PCI

Use `zig build run -Dvirtio-pci=true` to attach both disks, the entropy source and the NIC as modern PCI devices. The default launcher keeps the MMIO configuration. Both modes use the same kernel image and interactive `cater-data.img`. Shut down the guest before switching modes.

### Enumeration and resource ownership

The BSP finds the first enabled `pci-host-ecam-generic` node in the FDT. `src/drivers/bus/pci.zig` checks `reg` and `bus-range` and maps one MiB of ECAM per reachable bus. It scans multifunction slots and follows the secondary bus numbers of bridges configured by UEFI. The kernel publishes a read-only snapshot before starting secondary CPUs. `lspci` reads it through the [native PCI syscall](userspace-and-syscalls.md).

For supported VirtIO endpoints, the driver temporarily disables decoding and bus mastering to measure assigned 32-bit and 64-bit memory BARs. It restores the original BAR and command values after probing. `pci_layout.zig` translates each aperture using the host's `ranges`, checks conventional capability links for cycles, and validates lengths, alignments and notification offsets before the driver uses them. PCI interrupt pins are swizzled at each bridge. The root slot and pin select a PLIC source through `interrupt-map-mask` and `interrupt-map`.

### Transport

The [VirtIO PCI transport](https://docs.oasis-open.org/virtio/virtio/v1.2/virtio-v1.2.html) in `virtio_pci.zig` recognizes modern device IDs `1af4:1041` (Ethernet), `1af4:1042` (block) and `1af4:1044` (entropy). The common configuration, notification and ISR capabilities are mandatory. Ethernet and block devices also require device-specific configuration space. Each queue gets a 16-bit notification register selected by its offset and the device multiplier. Bus mastering starts after queue setup. The NIC and entropy source each acknowledge INTx by reading their ISR byte. The IRQ dispatcher checks both devices before completing a shared line. Block completions remain polled.

The current target is QEMU `virt` with coherent identity DMA, firmware-assigned memory BARs and a PLIC. PCI resource assignment, hotplug, legacy PCI I/O ports, MSI and MSI-X remain unsupported.

### Verification

Both PCI boots also run the [storage recovery and paging checks](#verification).

`zig build test-qemu -Dvirtio-pci=true` boots once with a root-bus NIC and again with the NIC behind a PCIe root port. Each boot checks driver transport markers, two PCI disks, one NIC, the configured entropy device count, the expected bridge placement and ten ICMP replies. The second boot must also read the first boot's temporary FAT32 data. `zig build test-qemu` retains the MMIO v1 and v2 checks.

## 8. VirtIO entropy

The BSP claims the first usable [VirtIO entropy device](https://github.com/oasis-tcs/virtio-spec/blob/master/device-types/entropy/description.tex) with a routed interrupt. Device ID 4 has one request queue and no device-specific feature bits. The kernel relies on the host for entropy quality. It has no software pool or independent generator.

The driver posts a single 1024-byte writable descriptor. The [service](../src/subsystems/entropy.zig) consumes the exact used length under its rank-3 lock, scrubs consumed bytes and reposts only after the last byte. A bad descriptor ID, unexpected index or length outside 1–1024 stops the stream. A timeout leaves the original transfer in flight. Its two DMA pages stay pinned.

Readers register with the I/O waiter before checking readiness. The IRQ handler acknowledges the device and wakes subscribers after releasing the lock. Only the BSP's initial exec may need to poll before the idle thread can sleep. See [the userspace contract](userspace-and-syscalls.md#entropy-and-startup-data) for error handling and tests.
