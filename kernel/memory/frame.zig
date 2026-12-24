//! Physical Memory Manager: `PageFrame` metadata database & intrusive Buddy allocator.
//!
//! Manages 4 KiB physical page frames across orders `0..max_order` (`4 KiB` to
//! `4 MiB` contiguous blocks). Free blocks are linked intrusively through
//! `PageFrame.list_node` (`std.DoublyLinkedList.Node`) requiring zero heap
//! allocations. Each frame also carries an atomic `ref_count` supporting
//! shared `VmObject` backing and future Copy-on-Write (CoW).

const std = @import("std");
const addr = @import("addr.zig");
const align_util = @import("../lib/align.zig");
const boot_info = @import("../boot/boot_info.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;
/// Number of offset bits in a base page.
pub const page_shift = addr.page_shift;

/// Maximum buddy allocation order (`2^10 * 4 KiB = 4 MiB` contiguous block).
pub const max_order: usize = 10;
/// Total number of order buckets (`0..=max_order`).
pub const order_count: usize = max_order + 1;
/// Alignment in pages for the Buddy zone base PFN so XOR buddy indices stay in-bounds.
pub const max_block_pages: usize = @as(usize, 1) << max_order;

/// Per-frame state flags packed into 16 bits.
pub const PageFlags = packed struct(u16) {
    reserved: bool = true,
    allocated: bool = false,
    in_buddy: bool = false,
    slab: bool = false,
    kernel: bool = false,
    dirty: bool = false,
    _pad: u10 = 0,
};

/// Metadata descriptor for a single 4 KiB physical frame (32 bytes per 4 KiB = 0.78% overhead).
pub const PageFrame = struct {
    list_node: std.DoublyLinkedList.Node = .{},
    ref_count: std.atomic.Value(u32) = .init(0),
    order: u8 = 0,
    slab_class: u8 = 0,
    flags: PageFlags = .{},
    slab_free_head: ?*anyopaque = null,
};

/// Snapshot of physical memory statistics.
pub const FrameStats = struct {
    base_pfn: usize,
    total_frames: usize,
    managed_usable_frames: usize,
    free_frames: usize,
};

/// Architecture-independent Buddy allocator engine (host-unit-testable).
pub const BuddyAllocator = struct {
    frames: []PageFrame = &.{},
    base_pfn: usize = 0,
    free_lists: [order_count]std.DoublyLinkedList = @splat(.{}),
    managed_usable_frames: usize = 0,
    free_frames: usize = 0,

    /// Initializes the buddy database with all frames marked reserved.
    pub fn init(frames: []PageFrame, base_pfn: usize) BuddyAllocator {
        std.debug.assert((base_pfn & (max_block_pages - 1)) == 0);
        for (frames) |*f| {
            f.* = .{};
        }
        return .{
            .frames = frames,
            .base_pfn = base_pfn,
        };
    }

    /// Releases a contiguous range of usable physical pages `[start_pfn, end_pfn)` into the buddy pools.
    pub fn addUsableRange(self: *BuddyAllocator, start_pfn: usize, end_pfn: usize) void {
        if (end_pfn <= start_pfn) return;
        const clamped_start = @max(start_pfn, self.base_pfn);
        const clamped_end = @min(end_pfn, self.base_pfn + self.frames.len);
        if (clamped_end <= clamped_start) return;

        var pfn = clamped_start;
        while (pfn < clamped_end) {
            const rel = pfn - self.base_pfn;
            const remaining = clamped_end - pfn;

            // Choose the largest power-of-two order aligned to `rel` that fits in `remaining`.
            var order: usize = max_order;
            while (order > 0) : (order -= 1) {
                const block_pages = @as(usize, 1) << @intCast(order);
                if ((rel & (block_pages - 1)) == 0 and block_pages <= remaining) {
                    break;
                }
            }

            const block_pages = @as(usize, 1) << @intCast(order);
            for (0..block_pages) |i| {
                self.frames[rel + i].flags = .{ .reserved = false, .allocated = true };
                self.frames[rel + i].ref_count.store(0, .monotonic);
            }
            self.managed_usable_frames += block_pages;
            self.freeBlockInternal(rel, @intCast(order));
            pfn += block_pages;
        }
    }

    /// Allocates `2^order` contiguous 4 KiB physical frames, returning the base physical address.
    pub fn allocPages(self: *BuddyAllocator, order: u8) ?PhysAddr {
        if (order > max_order) return null;

        var current_order: usize = order;
        while (current_order <= max_order) : (current_order += 1) {
            if (self.free_lists[current_order].popFirst()) |node| {
                const head_frame: *PageFrame = @fieldParentPtr("list_node", node);
                const rel_pfn = self.frameIndex(head_frame);
                head_frame.flags.in_buddy = false;

                // Split oversized blocks down to the requested `order`.
                while (current_order > order) {
                    current_order -= 1;
                    const half_pages = @as(usize, 1) << @intCast(current_order);
                    const buddy_rel = rel_pfn + half_pages;
                    const buddy = &self.frames[buddy_rel];
                    buddy.order = @intCast(current_order);
                    buddy.flags.in_buddy = true;
                    buddy.flags.allocated = false;
                    self.free_lists[current_order].prepend(&buddy.list_node);
                }

                const alloc_pages = @as(usize, 1) << @intCast(order);
                head_frame.order = order;
                head_frame.flags.allocated = true;
                head_frame.flags.in_buddy = false;
                head_frame.flags.slab = false;
                head_frame.ref_count.store(1, .release);

                for (1..alloc_pages) |i| {
                    self.frames[rel_pfn + i].flags.allocated = true;
                    self.frames[rel_pfn + i].flags.in_buddy = false;
                    self.frames[rel_pfn + i].order = 0;
                    self.frames[rel_pfn + i].ref_count.store(1, .release);
                }

                self.free_frames -= alloc_pages;
                return PhysAddr.fromPfn(self.base_pfn + rel_pfn);
            }
        }
        return null;
    }

    /// Frees a `2^order` contiguous block previously returned by `allocPages(order)`.
    pub fn freePages(self: *BuddyAllocator, phys: PhysAddr, order: u8) void {
        std.debug.assert(order <= max_order);
        std.debug.assert(phys.isAligned(page_size));
        const pfn = phys.toPfn();
        std.debug.assert(pfn >= self.base_pfn);
        const rel_pfn = pfn - self.base_pfn;
        std.debug.assert(rel_pfn < self.frames.len);
        std.debug.assert(!self.frames[rel_pfn].flags.reserved);
        std.debug.assert(self.frames[rel_pfn].flags.allocated);

        const block_pages = @as(usize, 1) << @intCast(order);
        for (0..block_pages) |i| {
            self.frames[rel_pfn + i].flags.allocated = false;
            self.frames[rel_pfn + i].flags.slab = false;
            self.frames[rel_pfn + i].slab_free_head = null;
            self.frames[rel_pfn + i].ref_count.store(0, .release);
        }

        self.freeBlockInternal(rel_pfn, order);
    }

    /// Returns a pointer to the `PageFrame` descriptor for physical address `phys`, or `null` if out of zone.
    pub fn getFrame(self: *BuddyAllocator, phys: PhysAddr) ?*PageFrame {
        const pfn = phys.toPfn();
        if (pfn < self.base_pfn) return null;
        const rel = pfn - self.base_pfn;
        if (rel >= self.frames.len) return null;
        return &self.frames[rel];
    }

    /// Increments the atomic reference count on an allocated frame.
    pub fn incRef(self: *BuddyAllocator, phys: PhysAddr) void {
        const frame = self.getFrame(phys) orelse unreachable;
        const prev = frame.ref_count.fetchAdd(1, .monotonic);
        std.debug.assert(prev >= 1);
    }

    /// Decrements the atomic reference count on an order-0 frame and returns true if it reached 0 and was freed.
    pub fn decRef(self: *BuddyAllocator, phys: PhysAddr) bool {
        const frame = self.getFrame(phys) orelse unreachable;
        const prev = frame.ref_count.fetchSub(1, .acq_rel);
        std.debug.assert(prev >= 1);
        if (prev == 1) {
            self.freePages(phys, 0);
            return true;
        }
        return false;
    }

    /// Returns current frame accounting statistics.
    pub fn stats(self: *const BuddyAllocator) FrameStats {
        return .{
            .base_pfn = self.base_pfn,
            .total_frames = self.frames.len,
            .managed_usable_frames = self.managed_usable_frames,
            .free_frames = self.free_frames,
        };
    }

    fn freeBlockInternal(self: *BuddyAllocator, initial_rel_pfn: usize, initial_order: u8) void {
        var rel_pfn = initial_rel_pfn;
        var order = initial_order;
        const freed_pages = @as(usize, 1) << @intCast(initial_order);

        while (order < max_order) {
            const buddy_rel = rel_pfn ^ (@as(usize, 1) << @intCast(order));
            if (buddy_rel >= self.frames.len) break;

            const buddy = &self.frames[buddy_rel];
            if (buddy.flags.reserved or !buddy.flags.in_buddy or buddy.order != order) {
                break;
            }

            // Coalesce with sibling buddy block.
            self.free_lists[order].remove(&buddy.list_node);
            buddy.flags.in_buddy = false;
            rel_pfn = @min(rel_pfn, buddy_rel);
            order += 1;
        }

        const merged = &self.frames[rel_pfn];
        merged.order = order;
        merged.flags.allocated = false;
        merged.flags.in_buddy = true;
        self.free_lists[order].prepend(&merged.list_node);
        self.free_frames += freed_pages;
    }

    fn frameIndex(self: *const BuddyAllocator, frame: *const PageFrame) usize {
        return (@intFromPtr(frame) - @intFromPtr(self.frames.ptr)) / @sizeOf(PageFrame);
    }
};

// ---------------------------------------------------------------------------
// Global Kernel PMM Singleton (SMP-protected via IRQ-save spinlock)
// ---------------------------------------------------------------------------

var global_buddy: BuddyAllocator = .{};
var global_lock: std.atomic.Value(bool) = .init(false);
var global_irq_save: ?*const fn () usize = null;
var global_irq_restore: ?*const fn (usize) void = null;
var global_initialized: bool = false;

/// Registers architecture IRQ save/restore hooks so PMM locks cannot deadlock with IRQ handlers.
pub fn setIrqHooks(save_fn: *const fn () usize, restore_fn: *const fn (usize) void) void {
    global_irq_save = save_fn;
    global_irq_restore = restore_fn;
}

/// Initializes the global kernel PMM from `BootInfo.memory_map`.
///
/// Carves the `[]PageFrame` descriptor database from the largest usable region
/// via HHDM and populates all remaining usable pages into the Buddy pools.
pub fn initFromBootInfo(info: *const boot_info.BootInfo) FrameStats {
    var min_pfn: usize = std.math.maxInt(usize);
    var max_pfn: usize = 0;

    for (info.memory_map) |region| {
        if (region.kind != .usable or region.length < page_size) continue;
        const start_pa = region.base.alignUp(page_size);
        const end_pa = PhysAddr.fromInt(region.base.value + region.length).alignDown(page_size);
        if (end_pa.value <= start_pa.value) continue;
        min_pfn = @min(min_pfn, start_pa.toPfn());
        max_pfn = @max(max_pfn, end_pa.toPfn());
    }
    std.debug.assert(max_pfn > min_pfn);

    // Align zone boundaries to `max_block_pages` (4 MiB) so XOR buddy math stays strictly in-bounds.
    const zone_base_pfn = align_util.alignDown(min_pfn, max_block_pages);
    const zone_end_pfn = align_util.alignUp(max_pfn, max_block_pages);
    const total_frames = zone_end_pfn - zone_base_pfn;
    const db_bytes = align_util.alignUp(total_frames * @sizeOf(PageFrame), page_size);
    const db_pages = db_bytes >> page_shift;

    // Carve contiguous physical memory for the `[]PageFrame` metadata array from a usable region.
    var db_phys: ?PhysAddr = null;
    for (info.memory_map) |region| {
        if (region.kind != .usable) continue;
        const start_pa = region.base.alignUp(page_size);
        const end_pa = PhysAddr.fromInt(region.base.value + region.length).alignDown(page_size);
        if (end_pa.value > start_pa.value and (end_pa.value - start_pa.value) >= db_bytes) {
            db_phys = start_pa;
            break;
        }
    }
    const meta_pa = db_phys orelse @panic("PMM: insufficient contiguous RAM for PageFrame metadata array");
    const meta_start_pfn = meta_pa.toPfn();
    const meta_end_pfn = meta_start_pfn + db_pages;

    const frames_ptr = meta_pa.toManyPtr(PageFrame);
    global_buddy = BuddyAllocator.init(frames_ptr[0..total_frames], zone_base_pfn);

    // Populate all usable regions while excluding the carved metadata array range.
    for (info.memory_map) |region| {
        if (region.kind != .usable or region.length < page_size) continue;
        const start_pfn = region.base.alignUp(page_size).toPfn();
        const end_pfn = PhysAddr.fromInt(region.base.value + region.length).alignDown(page_size).toPfn();
        if (end_pfn <= start_pfn) continue;

        if (end_pfn <= meta_start_pfn or start_pfn >= meta_end_pfn) {
            global_buddy.addUsableRange(start_pfn, end_pfn);
        } else {
            if (start_pfn < meta_start_pfn) {
                global_buddy.addUsableRange(start_pfn, meta_start_pfn);
            }
            if (end_pfn > meta_end_pfn) {
                global_buddy.addUsableRange(meta_end_pfn, end_pfn);
            }
        }
    }

    global_initialized = true;
    return global_buddy.stats();
}

/// Allocates `2^order` contiguous physical frames from the global SMP-safe PMM.
pub fn allocPages(order: u8) ?PhysAddr {
    const irq = lockGlobal();
    defer unlockGlobal(irq);
    return global_buddy.allocPages(order);
}

/// Allocates a single zero-filled 4 KiB physical page frame via HHDM.
pub fn allocZeroedPage() ?PhysAddr {
    const pa = allocPages(0) orelse return null;
    const ptr = pa.toManyPtr(u8);
    @memset(ptr[0..page_size], 0);
    return pa;
}

/// Frees a `2^order` contiguous block back to the global SMP-safe PMM.
pub fn freePages(phys: PhysAddr, order: u8) void {
    const irq = lockGlobal();
    defer unlockGlobal(irq);
    global_buddy.freePages(phys, order);
}

/// Frees a single 4 KiB physical page frame (convenience callback matching `hal.mmu_types.FrameFreeFn`).
pub fn freeSinglePage(phys: PhysAddr) void {
    freePages(phys, 0);
}

/// Returns the `PageFrame` descriptor for `phys` in the global PMM.
pub fn getFrame(phys: PhysAddr) ?*PageFrame {
    return global_buddy.getFrame(phys);
}

/// Increments the reference count of an allocated frame in the global PMM.
pub fn incRef(phys: PhysAddr) void {
    global_buddy.incRef(phys);
}

/// Decrements the reference count of an order-0 frame, freeing it when count hits zero.
pub fn decRef(phys: PhysAddr) bool {
    const frame = global_buddy.getFrame(phys) orelse unreachable;
    const prev = frame.ref_count.fetchSub(1, .acq_rel);
    std.debug.assert(prev >= 1);
    if (prev == 1) {
        freePages(phys, 0);
        return true;
    }
    return false;
}

/// Returns the current atomic reference count for `phys` (0 if out of zone or free).
pub fn refCount(phys: PhysAddr) u32 {
    const f = global_buddy.getFrame(phys) orelse return 0;
    return f.ref_count.load(.acquire);
}

/// Returns current global PMM accounting statistics.
pub fn globalStats() FrameStats {
    const irq = lockGlobal();
    defer unlockGlobal(irq);
    return global_buddy.stats();
}

fn lockGlobal() usize {
    const saved = if (global_irq_save) |f| f() else 0;
    while (global_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
    return saved;
}

fn unlockGlobal(saved_irq: usize) void {
    global_lock.store(false, .release);
    if (global_irq_restore) |f| f(saved_irq);
}

test "buddy allocator splitting, coalescing, holes, OOM, and atomic refcount" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const total: usize = 2048; // 2 * max_block_pages (8 MiB simulated zone)
    const frames = try alloc.alloc(PageFrame, total);
    defer alloc.free(frames);

    const base_pfn: usize = 0x80000; // Matches RISC-V 2 GiB RAM base
    var buddy = BuddyAllocator.init(frames, base_pfn);

    // Add two usable regions separated by a reserved hole.
    buddy.addUsableRange(base_pfn + 3, base_pfn + 300);
    buddy.addUsableRange(base_pfn + 512, base_pfn + 1024);

    const initial_free = buddy.stats().free_frames;
    try testing.expectEqual(@as(usize, 297 + 512), initial_free);

    // Allocate order-0, order-2, and order-9 blocks and verify alignment.
    const p0 = buddy.allocPages(0) orelse return error.TestUnexpectedResult;
    const p2 = buddy.allocPages(2) orelse return error.TestUnexpectedResult;
    const p9 = buddy.allocPages(9) orelse return error.TestUnexpectedResult;
    try testing.expect(p2.isAligned(4 * page_size));
    try testing.expect(p9.isAligned(512 * page_size));
    try testing.expectEqual(initial_free - (1 + 4 + 512), buddy.stats().free_frames);

    // Order-10 (1024 pages) cannot fit -> must return null cleanly.
    try testing.expectEqual(@as(?PhysAddr, null), buddy.allocPages(10));

    // Verify atomic reference counting on order-0 frame.
    buddy.incRef(p0);
    try testing.expect(!buddy.decRef(p0)); // 2 -> 1
    try testing.expect(buddy.decRef(p0)); // 1 -> 0 (auto-freed)

    buddy.freePages(p2, 2);
    buddy.freePages(p9, 9);

    // Full coalescing must restore exact initial free frame count and re-allow order-9 allocation.
    try testing.expectEqual(initial_free, buddy.stats().free_frames);
    const p9_again = buddy.allocPages(9) orelse return error.TestUnexpectedResult;
    buddy.freePages(p9_again, 9);
    try testing.expectEqual(initial_free, buddy.stats().free_frames);
}
