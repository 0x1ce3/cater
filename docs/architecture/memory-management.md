# Memory Management Architecture

Cater implements a **3-tier memory management subsystem** built atop the 64-bit Higher-Half Direct Map (HHDM) invariant.

## 1. Strongly Typed Addresses (`kernel/memory/addr.zig`)

[Layer 0](../../kernel/lib/addr.zig) defines the physical and virtual types and the boot-time HHDM offset. The [memory API](../../kernel/memory/addr.zig) exports those same definitions to keep page table, scheduler and allocator addresses interchangeable only within their own type.

Raw integer addresses are a major source of kernel bugs (accidentally dereferencing physical addresses or double-applying HHDM offsets). Cater wraps addresses in zero-cost distinct structs:
- `PhysAddr { value: u64 }`: Physical memory address. Converted to a kernel virtual pointer exclusively through `PhysAddr.toVirt(hhdm_offset)` or `PhysAddr.toPtr(T, hhdm_offset)`.
- `VirtAddr { value: u64 }`: Canonical virtual address.

## 2. Virtual Address Space Layout

The [shared walker](../../kernel/hal/page_table.zig) owns allocation, traversal
and teardown. Each HAL encodes its own descriptors. AArch64 uses four levels
of 4 KiB translation tables. `TTBR1_EL1` keeps the kernel mapped across
switches and `TTBR0_EL1` holds only the current process. Kernel-only contexts
disable lower-address walks. PAN stays set during user copies through the
HHDM. The HAL uses inner-shareable TLB invalidation before reclaiming shared
translations. Device, framebuffer and ordinary RAM mappings have separate
memory attributes.

The [x86-64 HAL](../../kernel/hal/arch/x86_64/mmu.zig) uses four levels.
Each CR3 maps a private low half and shared supervisor entries above it.
SMEP and SMAP stay enabled while usercopy walks user mappings and copies
through the HHDM. The kernel keeps PCID and PGE off so a CR3 reload also
flushes shared translations. Remote CPUs acknowledge a reload before a
removed mapping can be reused. See [SMP](concurrency-and-smp.md).

RISC-V negotiates **Sv48** via Limine with a fallback to **Sv39**.

| Region | Sv39 Range | Sv48 Range | Attributes |
| :--- | :--- | :--- | :--- |
| User VMAR Space | `0x0000_0000_0001_0000` – `0x0000_003F_FFFF_FFFF` | `0x0000_0000_0001_0000` – `0x0000_003F_FFFF_FFFF` | `U`, 64 KiB null guard, per-mapping R/W/X |
| HHDM Direct Map | Limine HHDM base (`0xFFFF_FFC0_0000_0000`+) | Limine HHDM base (`0xFFFF_8000_0000_0000`+) | `R+W`, `NX`, `Global` |
| Dynamic Kernel VMAR | `0xFFFF_FFE0_0000_0000` – `0xFFFF_FFFF_7FFF_FFFF` | `0xFFFF_C000_0000_0000` – `0xFFFF_FFFF_7FFF_FFFF` | Per-mapping (`NX` default) |
| Kernel Image | `0xFFFF_FFFF_8000_0000` – `0xFFFF_FFFF_FFFF_FFFF` | `0xFFFF_FFFF_8000_0000` – `0xFFFF_FFFF_FFFF_FFFF` | Strict W^X (`.text` R+X, `.rodata` R, `.data/.bss` R+W) |

## 3. Tier 1 — Physical Memory Manager (`kernel/memory/frame.zig`)

- **PageFrame Metadata Database**: During boot, Cater computes `max_phys_addr` from `BootInfo.memory_map` and carves a contiguous `[]PageFrame` array (32 bytes per 4 KiB frame = 0.78% overhead) from the largest usable region via HHDM.
- **Intrusive Buddy Allocator**: Free power-of-two blocks of orders `0..10` (`4 KiB` up to `4 MiB`) are chained directly through `PageFrame.list_node` (`std.DoublyLinkedList.Node`), requiring zero external metadata heap allocations.
- **Splitting & Coalescing**: Allocating order `k` splits the smallest available block `j >= k`. Freeing a block iteratively checks its XOR buddy `pfn ^ (1 << order)` and coalesces whenever the buddy is free, non-reserved, and at matching `order`.
- **Atomic Reference Counting**: Each `PageFrame` stores `ref_count: std.atomic.Value(u32)`. Order-0 frames owned by `VmObject`s use `incRef`/`decRef` so future Copy-on-Write (CoW) and shared memory mappings automatically reclaim frames when the final reference drops to zero.

## 4. Tier 2 — Slab / Size-Class Kernel Heap (`kernel/memory/slab.zig`)

- Provides 8 fixed power-of-two size classes (`16, 32, 64, 128, 256, 512, 1024, 2048` bytes), each managing 4 KiB slab pages backed by the Buddy PMM with intrusive free-object singly-linked lists and `PageFrame.flags.slab` tagging.
- Allocations `>= 4096` bytes or with alignments exceeding slab granularity delegate directly to Buddy PMM page blocks and track order in `PageFrame`.
- Exposes a thread-safe `std.mem.Allocator` (`mm.slab.allocator()`) supporting Zig `0.17.1`'s full VTable (`alloc`, `resize`, `remap`, `free`).

## 5. Tier 3 — VMO, VMAR & HAL Page Tables (`kernel/memory/vmo.zig`, `kernel/memory/vmar.zig`)

Inspired by Zircon and Windows NT, virtual memory semantics are cleanly split from hardware PTE encoding:

- **`VmObject` (VMO)**: A reference-counted kernel object (`ob.ObjectHeader`, `ObjectType.vm_object`) representing a backing store of memory pages:
  - `.anonymous`: Demand or eagerly allocated physical frames managed via `PageFrame` refcounts.
  - `.physical`: Contiguous physical/MMIO address range (used for device MMIO mappings and DMA).
- **`VmAddressRegion` (VMAR)**: A reference-counted address-range manager backed by Zig's intrusive `std.Treap` (`key = base VirtAddr`). Tracks all mapped regions, enforces non-overlapping intervals, allocates free virtual gaps (including unmapped guard pages for kernel stacks), and commits/unmaps PTEs through `hal.Mmu`.
- **Kernel Page Table Switch**: Before waking secondary CPUs, Cater constructs its own kernel root page table with strict **W^X** enforcement across kernel ELF sections (`.text` R+X, `.rodata` R, `.data`/`.bss` R+W), maps HHDM using 2 MiB / 1 GiB huge pages where aligned, maps discovered MMIO peripherals, and activates the kernel root through the HAL.

### Mapping budgets

[AddressSpace](../../kernel/memory/address_space.zig) records the page-rounded length of every region. Writable private data and the initial stack are separate subsets. Each operation receives the caller's [limits](../userspace/processes.md#memory-limits), so a temporary `vfork` borrower can have different ceilings from its parent. Fork copies the totals along with the regions. Residency follows installed translations, including pages kept inaccessible by `PROT_NONE`. File eviction removes translations without reducing the address reservation.

The [projection](../../kernel/memory/footprint.zig) subtracts the overlapping parts of existing ranges, adds the requested ranges and checks each growing category. The VM lock covers this calculation through publication. This lets a replacement reclaim its own space and keeps an over-limit process able to shrink a mapping. Permission changes use the same calculation before either boundary is split. The raw `brk` call returns the old break when a new page would exceed a ceiling.

A private snapshot first checks the proposed range without changing the allocation cursor. It releases the VM lock for file I/O and checks again when installing the pages. Before a fixed replacement removes any original leaf, it reserves the VMA splits and prepares the new frames and page-table branches. The HAL's `prepare4k` leaves existing leaves untouched. Unused intermediate tables are reusable until root destruction. An anonymous replacement temporarily needs space for both sets of frames. The kernel suite injects allocation failures and verifies the original CoW leaves, mapping totals and final frame count.

### Private page protections

An anonymous range, a native VMO and a private file snapshot share the same page installer. A snapshot records its file-backed limit as an absolute virtual address. Splitting or clipping the range preserves that limit, and a fault on a whole page beyond the limit raises `SIGBUS`. Shared file pages follow the separate pager path below.

The address-space lock serializes `mprotect` with faults and page-table changes. The kernel checks coverage and reserves metadata for both boundary splits before modifying hardware translations. A protected page with no user access keeps a supervisor-only leaf so unmapping and restoring access can still find its frame. A write upgrade examines the frame reference count, including on pages that were read-only at fork. A shared private frame must first go through copy-on-write. The heap grows by extending a contiguous writable heap tail or creating a new one after a protected interval.

### Shared address spaces

The first thread clone marks the page-table root as shared before the new task becomes runnable. The mark lasts through the final context switch. Fork demotions, CoW replacement and protection changes use synchronous HAL translation fences across CPUs. The HAL also synchronizes instruction fetch across CPUs when publishing executable pages. A user copyout revalidates a writable translation under the VM lock and holds it for at most one page, preventing fork or unmap from redirecting the store.

Unmap retains up to 32 retired frames per batch until the remote fence completes. A subsequent stack allocation can reuse the released address range and intermediate page tables. A thread's exit word and each futex use the same aligned HHDM access path. See [thread lifetime](concurrency-and-smp.md#thread-lifetime) for the final root handoff.

### Shared file pages

A [shared file mapping](../userspace/files.md#file-mappings-and-writeback) starts as a range in `AddressSpace` with a file offset and a `Pager` supplied by the filesystem. Reserving a large range allocates no data frames. A fault resolves the offset through the provider and installs a 4 KiB translation. The same path serves `SUM=0` user copies. Each translation and each in-flight user copy holds its own reference in addition to the cache's reference.

The [FatFs cache](../../kernel/fs/fat/vfs.zig) holds up to 64 frames (256 KiB) per mapped file across all aliases. It reuses a frame in round-robin order when full or when allocation fails. [Revocation](concurrency-and-smp.md#file-mapping-lifetime) removes the translations before the cache compares the page with disk and writes any changes. Pinned frames are skipped. A fault that cannot obtain a frame, complete backing I/O or install a translation gives the user process `SIGBUS`. This policy bounds file data per cache. It does not provide system-wide reclamation or swapping.
