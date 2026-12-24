//! Virtual Memory Address Region (`VmAddressRegion` / VMAR) manager.
//!
//! Tracks non-overlapping virtual mappings inside an address window using Zig
//! 0.17.1's intrusive `std.Treap`, supporting dynamic virtual gap allocation,
//! VMO mapping/unmapping, unmapped guard pages (for kernel thread stacks), and
//! hardware page-table synchronization through `hal.Mmu`.

const std = @import("std");
const mem = std.mem;
const addr = @import("addr.zig");
const frame = @import("frame.zig");
const vmo_mod = @import("vmo.zig");
const hal = @import("../hal/hal.zig");
const align_util = @import("../lib/align.zig");
const ob = @import("../objects/object.zig");

/// Address in a virtual mapping.
pub const VirtAddr = addr.VirtAddr;
/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Architecture-independent page permissions and attributes.
pub const PageFlags = hal.mmu_types.PageFlags;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;

fn compareVirtAddr(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

const MappingTreap = std.Treap(u64, compareVirtAddr);

/// Single mapped virtual region tracked inside a `VmAddressRegion`.
pub const VmMapping = struct {
    /// Virtual base address of the reservation (including any leading guard page).
    reservation_base: VirtAddr,
    /// Total virtual reservation length in bytes (guard + mapped bytes).
    reservation_size: usize,
    /// Virtual base address where the VMO pages actually start (`reservation_base + guard_bytes`).
    mapped_base: VirtAddr,
    /// Length of mapped VMO pages in bytes.
    mapped_size: usize,
    /// Retained backing `VmObject`.
    vmo: *vmo_mod.VmObject,
    /// Page permissions applied in hardware PTEs.
    flags: PageFlags,
    /// Intrusive treap node keyed by `reservation_base.value`.
    treap_node: MappingTreap.Node = undefined,
};

/// Errors returned by VMAR virtual space operations.
pub const VmarError = error{
    OutOfMemory,
    OutOfVirtualSpace,
    NotFound,
    InvalidRange,
} || hal.mmu_types.MapError;

/// Address-range manager binding `VmObject`s into a hardware `PageTableRoot`.
pub const VmAddressRegion = struct {
    /// Unified intrusive kernel object header (`ob.ObjectType.vm_address_region`).
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    pt_root: hal.Mmu.PageTableRoot,
    base: VirtAddr,
    size: usize,
    mappings: MappingTreap = .{},
    lock: std.atomic.Value(bool) = .init(false),

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyNoop,
    };

    fn destroyNoop(_: *ob.ObjectHeader) void {}

    /// Initializes a VMAR governing `[base, base + size)` within `pt_root`.
    pub fn init(
        allocator: mem.Allocator,
        pt_root: hal.Mmu.PageTableRoot,
        base: VirtAddr,
        size: usize,
    ) VmAddressRegion {
        std.debug.assert(base.isAligned(page_size));
        std.debug.assert(align_util.isAligned(size, page_size));
        return .{
            .header = ob.ObjectHeader.init(.vm_address_region, &object_vtable),
            .allocator = allocator,
            .pt_root = pt_root,
            .base = base,
            .size = size,
        };
    }

    /// Finds a free virtual gap, maps `vmo` with `flags`, and optionally reserves a leading unmapped guard region.
    ///
    /// Returns the virtual base address of the **mapped** region (`reservation_base + guard_bytes`).
    pub fn mapVmo(
        self: *VmAddressRegion,
        vmo: *vmo_mod.VmObject,
        flags: PageFlags,
        guard_bytes: usize,
    ) VmarError!VirtAddr {
        if (!align_util.isAligned(guard_bytes, page_size)) return error.InvalidAlignment;
        const total_reserve = guard_bytes + vmo.size_bytes;
        if (total_reserve == 0) return error.InvalidRange;

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        const reserve_base = self.findFreeGapLocked(total_reserve) orelse return error.OutOfVirtualSpace;
        const map_base = reserve_base.add(guard_bytes);

        const mapping = try self.allocator.create(VmMapping);
        errdefer self.allocator.destroy(mapping);

        // Commit every 4 KiB page of the VMO into hardware page tables.
        var mapped_pages: usize = 0;
        errdefer {
            for (0..mapped_pages) |i| {
                const va = map_base.add(@as(u64, i) * page_size);
                _ = self.pt_root.unmap4k(va) catch {};
            }
        }

        for (0..vmo.page_count) |i| {
            const pa = vmo.pagePhys(i).?;
            const va = map_base.add(@as(u64, i) * page_size);
            try self.pt_root.map(va, pa, .size_4k, flags, frame.allocZeroedPage);
            mapped_pages += 1;
        }

        vmo.retain();
        mapping.* = .{
            .reservation_base = reserve_base,
            .reservation_size = total_reserve,
            .mapped_base = map_base,
            .mapped_size = vmo.size_bytes,
            .vmo = vmo,
            .flags = flags,
        };

        var entry = self.mappings.getEntryFor(reserve_base.value);
        std.debug.assert(entry.node == null);
        entry.set(&mapping.treap_node);

        return map_base;
    }

    /// Unmaps the mapping starting at `mapped_base`, flushes TLBs, and releases its VMO reference.
    pub fn unmap(self: *VmAddressRegion, mapped_base: VirtAddr, guard_bytes: usize) VmarError!void {
        const reserve_base = VirtAddr.fromInt(mapped_base.value - guard_bytes);

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        var entry = self.mappings.getEntryFor(reserve_base.value);
        const node = entry.node orelse return error.NotFound;
        const mapping: *VmMapping = @fieldParentPtr("treap_node", node);
        std.debug.assert(mapping.mapped_base.value == mapped_base.value);

        entry.set(null);

        for (0..mapping.vmo.page_count) |i| {
            const va = mapping.mapped_base.add(@as(u64, i) * page_size);
            _ = self.pt_root.unmap4k(va) catch {};
        }

        // The creator, last user and reaper can run on different CPUs. A
        // stale translation can redirect the next stack's initial frame to
        // a freed page. Keep the gap reserved until all CPUs invalidate it.
        hal.Mmu.flushShared(mapping.mapped_base, mapping.mapped_size);
        mapping.vmo.release();
        self.allocator.destroy(mapping);
    }

    /// Scans the sorted intrusive Treap for the first free virtual gap of at least `needed_bytes`.
    fn findFreeGapLocked(self: *const VmAddressRegion, needed_bytes: usize) ?VirtAddr {
        const region_end = self.base.value + self.size;
        var cursor = self.base.value;

        var cur_node = self.mappings.getMin();
        while (cur_node) |node| {
            const m: *const VmMapping = @fieldParentPtr("treap_node", node);
            if (m.reservation_base.value >= cursor and (m.reservation_base.value - cursor) >= needed_bytes) {
                return VirtAddr.fromInt(cursor);
            }
            const next_cursor = m.reservation_base.value + m.reservation_size;
            if (next_cursor > cursor) cursor = next_cursor;
            cur_node = node.next();
        }

        if (region_end >= cursor and (region_end - cursor) >= needed_bytes) {
            return VirtAddr.fromInt(cursor);
        }
        return null;
    }

    fn acquireLock(self: *VmAddressRegion) usize {
        const saved = hal.Cpu.saveAndDisableIrq();
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            hal.Cpu.pause();
        }
        return saved;
    }

    fn releaseLock(self: *VmAddressRegion, saved_irq: usize) void {
        self.lock.store(false, .release);
        hal.Cpu.restoreIrq(saved_irq);
    }
};
