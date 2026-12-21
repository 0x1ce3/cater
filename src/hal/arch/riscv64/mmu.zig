//! RISC-V 64 Sv39 & Sv48 hardware page table implementation.
//!
//! Implements `hal.Mmu` supporting 3-level (Sv39) and 4-level (Sv48) translation
//! trees with 4 KiB, 2 MiB, and 1 GiB leaf mappings, strict non-leaf PTE
//! hygiene (only `V=1` set on internal branch entries per the RISC-V spec),
//! proactive `A`/`D` leaf bits, local `sfence.vma`, and remote SBI `RFENCE`
//! TLB shootdowns.

const std = @import("std");
const csr = @import("csr.zig");
const sbi = @import("sbi.zig");
const mmu_types = @import("../../mmu.zig");
const addr = @import("../../../lib/addr.zig");

pub const PhysAddr = addr.PhysAddr;
pub const VirtAddr = addr.VirtAddr;
pub const PageFlags = mmu_types.PageFlags;
pub const PageSize = mmu_types.PageSize;
pub const MapError = mmu_types.MapError;

/// RISC-V Sv39/Sv48 Page Table Entry (PTE) bit flags.
pub const PteBits = struct {
    pub const valid: u64 = 1 << 0;
    pub const read: u64 = 1 << 1;
    pub const write: u64 = 1 << 2;
    pub const exec: u64 = 1 << 3;
    pub const user: u64 = 1 << 4;
    pub const global: u64 = 1 << 5;
    pub const accessed: u64 = 1 << 6;
    pub const dirty: u64 = 1 << 7;
    /// Software-defined Copy-on-Write marker stored in RISC-V RSW bit 8.
    pub const cow: u64 = 1 << 8;
    pub const rwx_mask: u64 = read | write | exec;
};

/// Active hardware page table root descriptor.
pub const PageTableRoot = struct {
    root_phys: PhysAddr,
    levels: u8,
    asid: u16 = 0,

    /// Computes the exact `satp` register encoding for this translation root.
    pub fn satpValue(self: PageTableRoot) u64 {
        const mode: u64 = switch (self.levels) {
            3 => csr.SatpMode.sv39,
            4 => csr.SatpMode.sv48,
            5 => csr.SatpMode.sv57,
            else => unreachable,
        };
        return (mode << 60) | (@as(u64, self.asid) << 44) | (self.root_phys.value >> 12);
    }

    /// Maps `virt` -> `phys` at granularity `page_size` with attributes `flags`.
    pub fn map(
        self: PageTableRoot,
        virt: VirtAddr,
        phys: PhysAddr,
        size: PageSize,
        flags: PageFlags,
        alloc_frame: mmu_types.FrameAllocFn,
    ) MapError!void {
        const gran: usize = @backingInt(size);
        if (!virt.isAligned(gran) or !phys.isAligned(gran)) {
            return error.InvalidAlignment;
        }

        const target_level: u8 = switch (size) {
            .size_4k => 0,
            .size_2m => 1,
            .size_1g => 2,
        };
        const entry = try self.prepareLeaf(virt, target_level, alloc_frame);
        if ((entry.* & PteBits.valid) != 0) return error.AlreadyMapped;
        entry.* = encodeLeafPte(phys, flags);
    }

    /// Allocate missing branches without changing the leaf. Under the
    /// same VM lock a subsequent 4 KiB replacement needs no allocation.
    pub fn prepare4k(self: PageTableRoot, virt: VirtAddr, alloc_frame: mmu_types.FrameAllocFn) MapError!void {
        if (!virt.isAligned(addr.page_size)) return error.InvalidAlignment;
        _ = try self.prepareLeaf(virt, 0, alloc_frame);
    }

    fn prepareLeaf(self: PageTableRoot, virt: VirtAddr, target_level: u8, alloc_frame: mmu_types.FrameAllocFn) MapError!*u64 {
        if (target_level >= self.levels) return error.UnsupportedPageSize;

        var table_phys = self.root_phys;
        var level: u8 = self.levels - 1;

        while (level > target_level) : (level -= 1) {
            const entries = table_phys.toManyPtr(u64);
            const idx = vpnIndex(virt.value, level);
            const pte = entries[idx];

            if ((pte & PteBits.valid) == 0) {
                const next_phys = alloc_frame() orelse return error.OutOfMemory;
                // RISC-V spec requires branch PTEs to have R=W=X=U=G=A=D=0 and only V=1.
                entries[idx] = ((next_phys.value >> 12) << 10) | PteBits.valid;
                table_phys = next_phys;
            } else {
                if ((pte & PteBits.rwx_mask) != 0) {
                    // Encountered an existing huge leaf mapping overlapping this address.
                    return error.AlreadyMapped;
                }
                table_phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
            }
        }

        const leaf_entries = table_phys.toManyPtr(u64);
        const leaf_idx = vpnIndex(virt.value, target_level);
        return &leaf_entries[leaf_idx];
    }

    /// Unmaps a single 4 KiB page at `virt`, returning its previously mapped physical address.
    pub fn unmap4k(self: PageTableRoot, virt: VirtAddr) MapError!PhysAddr {
        if (!virt.isAligned(addr.page_size)) return error.InvalidAlignment;

        var table_phys = self.root_phys;
        var level: u8 = self.levels - 1;

        while (level > 0) : (level -= 1) {
            const entries = table_phys.toManyPtr(u64);
            const pte = entries[vpnIndex(virt.value, level)];
            if ((pte & PteBits.valid) == 0) return error.NotMapped;
            if ((pte & PteBits.rwx_mask) != 0) return error.UnsupportedPageSize;
            table_phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
        }

        const leaf_entries = table_phys.toManyPtr(u64);
        const leaf_idx = vpnIndex(virt.value, 0);
        const pte = leaf_entries[leaf_idx];
        if ((pte & PteBits.valid) == 0) return error.NotMapped;

        const phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
        leaf_entries[leaf_idx] = 0;
        csr.sfenceVmaAddr(@intCast(virt.value));
        return phys;
    }

    /// Walks the hardware page tables to translate `virt` to its mapped `PhysAddr`, or `null`.
    pub fn translate(self: PageTableRoot, virt: VirtAddr) ?PhysAddr {
        const leaf = self.queryLeaf(virt) orelse return null;
        const page_mask: u64 = @as(u64, @backingInt(leaf.size)) - 1;
        return PhysAddr.fromInt((leaf.phys.value & ~page_mask) | (virt.value & page_mask));
    }

    /// Inspects the leaf mapping covering `virt`, returning its aligned physical base, flags, and size.
    pub fn queryLeaf(self: PageTableRoot, virt: VirtAddr) ?mmu_types.LeafMapping {
        var table_phys = self.root_phys;
        var level: u8 = self.levels - 1;

        while (true) {
            const entries = table_phys.toManyPtr(u64);
            const pte = entries[vpnIndex(virt.value, level)];
            if ((pte & PteBits.valid) == 0) return null;

            const ppn = (pte >> 10) & 0x0FFF_FFFF_FFFF;
            if ((pte & PteBits.rwx_mask) != 0) {
                const sz: PageSize = switch (level) {
                    0 => .size_4k,
                    1 => .size_2m,
                    2 => .size_1g,
                    else => return null,
                };
                return .{
                    .phys = PhysAddr.fromInt(ppn << 12),
                    .flags = decodeLeafFlags(pte),
                    .size = sz,
                };
            }
            if (level == 0) return null;
            table_phys = PhysAddr.fromInt(ppn << 12);
            level -= 1;
        }
    }

    /// Inspects a 4 KiB leaf mapping at page-aligned `virt`, returning `null` if unmapped or non-4K.
    pub fn queryLeaf4k(self: PageTableRoot, virt: VirtAddr) ?mmu_types.LeafMapping {
        const leaf = self.queryLeaf(virt.alignDown(addr.page_size)) orelse return null;
        if (leaf.size != .size_4k) return null;
        return leaf;
    }

    /// Atomically replaces an existing 4 KiB leaf PTE's target frame and flags, flushing the local TLB.
    pub fn remap4k(
        self: PageTableRoot,
        virt: VirtAddr,
        new_phys: PhysAddr,
        new_flags: PageFlags,
    ) MapError!void {
        if (!virt.isAligned(addr.page_size) or !new_phys.isAligned(addr.page_size)) {
            return error.InvalidAlignment;
        }

        var table_phys = self.root_phys;
        var level: u8 = self.levels - 1;

        while (level > 0) : (level -= 1) {
            const entries = table_phys.toManyPtr(u64);
            const pte = entries[vpnIndex(virt.value, level)];
            if ((pte & PteBits.valid) == 0) return error.NotMapped;
            if ((pte & PteBits.rwx_mask) != 0) return error.UnsupportedPageSize;
            table_phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
        }

        const leaf_entries = table_phys.toManyPtr(u64);
        const leaf_idx = vpnIndex(virt.value, 0);
        if ((leaf_entries[leaf_idx] & PteBits.valid) == 0) return error.NotMapped;

        leaf_entries[leaf_idx] = encodeLeafPte(new_phys, new_flags);
        csr.sfenceVmaAddr(@intCast(virt.value));
    }

    /// Activates this page table root on the calling hart via `satp` + `sfence.vma`.
    pub fn activate(self: PageTableRoot) void {
        csr.writeSatpAndFlush(self.satpValue());
    }
};

/// Allocates and returns a fresh zeroed page table root with `levels` depth (3 = Sv39, 4 = Sv48).
pub fn createRoot(levels: u8, alloc_frame: mmu_types.FrameAllocFn) MapError!PageTableRoot {
    const root_phys = alloc_frame() orelse return error.OutOfMemory;
    return .{
        .root_phys = root_phys,
        .levels = levels,
    };
}

/// Allocates a per-process user root table sharing kernel upper-half entries `[256..512]`.
pub fn createUserRoot(
    kernel_root: PageTableRoot,
    alloc_frame: mmu_types.FrameAllocFn,
) MapError!PageTableRoot {
    const root_phys = alloc_frame() orelse return error.OutOfMemory;
    const dst = root_phys.toManyPtr(u64);
    const src = kernel_root.root_phys.toManyPtr(u64);
    @memcpy(dst[256..512], src[256..512]);
    return .{
        .root_phys = root_phys,
        .levels = kernel_root.levels,
    };
}

/// Recursively frees all lower-half (`0..256`) intermediate page table frames and `root` itself.
///
/// Caller must unmap and release all mapped user leaf data frames before invoking this function.
pub fn destroyUserRoot(root: PageTableRoot, free_frame: mmu_types.FrameFreeFn) void {
    const top_entries = root.root_phys.toManyPtr(u64);
    for (0..256) |i| {
        const pte = top_entries[i];
        if ((pte & PteBits.valid) == 0) continue;
        if ((pte & PteBits.rwx_mask) != 0) continue;
        const child_phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
        freeSubtree(child_phys, root.levels - 2, free_frame);
        top_entries[i] = 0;
    }
    free_frame(root.root_phys);
}

fn freeSubtree(table_phys: PhysAddr, level: u8, free_frame: mmu_types.FrameFreeFn) void {
    if (level > 0) {
        const entries = table_phys.toManyPtr(u64);
        for (0..512) |i| {
            const pte = entries[i];
            if ((pte & PteBits.valid) == 0) continue;
            if ((pte & PteBits.rwx_mask) != 0) continue;
            const child_phys = PhysAddr.fromInt(((pte >> 10) & 0x0FFF_FFFF_FFFF) << 12);
            freeSubtree(child_phys, level - 1, free_frame);
        }
    }
    free_frame(table_phys);
}

/// Returns the current hardware `satp` CSR value.
pub inline fn currentSatp() u64 {
    return csr.readSatp();
}

/// Flushes a single virtual address from the local hart TLB.
pub inline fn flushLocal(virt: VirtAddr) void {
    csr.sfenceVmaAddr(@intCast(virt.value));
}

/// Flushes all entries from the local hart TLB.
pub inline fn flushLocalAll() void {
    csr.sfenceVmaAll();
}

/// Invalidate a shared kernel mapping before its frames can be recycled.
/// SBI selects all available harts when the mask base is all ones.
pub fn flushShared(start: VirtAddr, size: usize) void {
    csr.sfenceVmaAll();
    const result = sbi.remoteSfenceVma(0, std.math.maxInt(usize), @intCast(start.value), size);
    if (!result.isSuccess()) @panic("shared TLB invalidation failed");
}

/// Executes a TLB shootdown across all online harts covering `[start, start + size)`.
pub fn flushRemote(hart_mask: usize, start: VirtAddr, size: usize) void {
    csr.sfenceVmaAll();
    if (hart_mask != 0) {
        _ = sbi.remoteSfenceVma(hart_mask, 0, @intCast(start.value), size);
    }
}

inline fn vpnIndex(va: u64, level: u8) usize {
    const shift: u6 = @intCast(12 + @as(u16, level) * 9);
    return @intCast((va >> shift) & 0x1FF);
}

inline fn encodeLeafPte(phys: PhysAddr, flags: PageFlags) u64 {
    var pte: u64 = ((phys.value >> 12) << 10) | PteBits.valid | PteBits.accessed;
    if (flags.readable) pte |= PteBits.read;
    if (flags.writable) pte |= PteBits.write | PteBits.dirty;
    if (flags.executable) pte |= PteBits.exec;
    if (flags.user) pte |= PteBits.user;
    if (flags.global) pte |= PteBits.global;
    if (flags.cow) pte |= PteBits.cow;
    return pte;
}

inline fn decodeLeafFlags(pte: u64) PageFlags {
    return .{
        .readable = (pte & PteBits.read) != 0,
        .writable = (pte & PteBits.write) != 0,
        .executable = (pte & PteBits.exec) != 0,
        .user = (pte & PteBits.user) != 0,
        .global = (pte & PteBits.global) != 0,
        .cow = (pte & PteBits.cow) != 0,
    };
}
