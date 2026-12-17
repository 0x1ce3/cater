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
const addr = @import("../../../mm/addr.zig");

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
        if ((leaf_entries[leaf_idx] & PteBits.valid) != 0) {
            return error.AlreadyMapped;
        }

        leaf_entries[leaf_idx] = encodeLeafPte(phys, flags);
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
        var table_phys = self.root_phys;
        var level: u8 = self.levels - 1;

        while (true) {
            const entries = table_phys.toManyPtr(u64);
            const pte = entries[vpnIndex(virt.value, level)];
            if ((pte & PteBits.valid) == 0) return null;

            const ppn = (pte >> 10) & 0x0FFF_FFFF_FFFF;
            if ((pte & PteBits.rwx_mask) != 0) {
                const page_shift: u6 = @intCast(12 + @as(u16, level) * 9);
                const page_mask = (@as(u64, 1) << page_shift) - 1;
                return PhysAddr.fromInt((ppn << 12) | (virt.value & page_mask));
            }
            if (level == 0) return null;
            table_phys = PhysAddr.fromInt(ppn << 12);
            level -= 1;
        }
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
    return pte;
}
