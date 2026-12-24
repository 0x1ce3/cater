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

/// Virtual address type used by invalidation calls.
pub const VirtAddr = addr.VirtAddr;
const PhysAddr = addr.PhysAddr;
const PageFlags = mmu_types.PageFlags;

// The boot hart publishes the vendor mode before creating any page tables.
var extended_attributes = std.atomic.Value(bool).init(false);

/// Match the T-Head MAEE mode detected by the direct Sv39 entry.
pub fn initMemoryAttributes(enabled: bool) void {
    extended_attributes.store(enabled, .release);
}

/// RISC-V Sv39/Sv48 Page Table Entry (PTE) bit flags.
const PteBits = struct {
    const valid: u64 = 1 << 0;
    const read: u64 = 1 << 1;
    const write: u64 = 1 << 2;
    const exec: u64 = 1 << 3;
    const user: u64 = 1 << 4;
    const global: u64 = 1 << 5;
    const accessed: u64 = 1 << 6;
    const dirty: u64 = 1 << 7;
    /// Software-defined Copy-on-Write marker stored in RISC-V RSW bit 8.
    const cow: u64 = 1 << 8;
    const rwx_mask: u64 = read | write | exec;
};

/// Page tables backed by RISC-V page descriptors.
pub const PageTableRoot = @import("../../page_table.zig").PageTable(Descriptors);
/// Create a kernel root backed by zeroed frames.
pub const createRoot = PageTableRoot.create;
/// Share kernel mappings with a new user address space.
pub const createUserRoot = PageTableRoot.createUser;
/// Release a detached user tree.
pub const destroyUserRoot = PageTableRoot.destroyUser;

/// Select the translation mode and physical page number. All roots use ASID zero.
pub fn satpValue(root: PageTableRoot) u64 {
    const mode: u64 = switch (root.levels) {
        3 => csr.SatpMode.sv39,
        4 => csr.SatpMode.sv48,
        5 => csr.SatpMode.sv57,
        else => unreachable,
    };
    return (mode << 60) | (root.root_phys.value >> 12);
}

const Descriptors = struct {
    /// A single root spans both halves of the address space.
    pub const split_roots = false;

    /// Check the hardware validity bit.
    pub inline fn valid(entry: u64) bool {
        return entry & PteBits.valid != 0;
    }

    /// RISC-V leaves carry at least one access permission.
    pub inline fn leaf(entry: u64, _: u8) bool {
        return entry & PteBits.rwx_mask != 0;
    }

    /// Recover the aligned address from the 44-bit PPN.
    pub inline fn address(entry: u64) PhysAddr {
        return PhysAddr.fromInt(((entry >> 10) & 0x0fff_ffff_ffff) << 12);
    }

    /// Only V may be set on a branch.
    pub inline fn branch(pa: PhysAddr, _: bool) u64 {
        return ((pa.value >> 12) << 10) | PteBits.valid;
    }

    /// Publish into a previously invalid slot under the VM lock.
    pub inline fn publish(slot: *u64, entry: u64) void {
        slot.* = entry;
    }

    /// Replace or remove a mapping and invalidate its local translation.
    pub inline fn replace(slot: *u64, va: VirtAddr, entry: u64) void {
        slot.* = entry;
        flushLocal(va);
    }

    /// Activate a root and discard stale ASID-zero entries.
    pub fn activate(root: PageTableRoot) void {
        csr.writeSatpAndFlush(satpValue(root));
    }

    /// Compare the local translation register with this root.
    pub fn isActive(root: PageTableRoot) bool {
        return csr.readSatp() == satpValue(root);
    }

    /// Encode hardware permissions and the software CoW marker.
    pub inline fn encode(phys: PhysAddr, flags: PageFlags, _: u8) u64 {
        var pte: u64 = ((phys.value >> 12) << 10) | PteBits.valid | PteBits.accessed;
        if (flags.readable) pte |= PteBits.read;
        if (flags.writable) pte |= PteBits.write | PteBits.dirty;
        if (flags.executable) pte |= PteBits.exec;
        if (flags.user) pte |= PteBits.user;
        if (flags.global) pte |= PteBits.global;
        if (flags.cow) pte |= PteBits.cow;
        if (extended_attributes.load(.acquire)) {
            pte |= if (flags.device) @as(u64, 9) << 60 else @as(u64, 7) << 60;
        }
        return pte;
    }

    /// Recover the logical access and ownership flags.
    pub inline fn decode(pte: u64) PageFlags {
        return .{
            .readable = (pte & PteBits.read) != 0,
            .writable = (pte & PteBits.write) != 0,
            .executable = (pte & PteBits.exec) != 0,
            .user = (pte & PteBits.user) != 0,
            .global = (pte & PteBits.global) != 0,
            .cow = (pte & PteBits.cow) != 0,
            .device = (pte >> 63) != 0,
        };
    }
};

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

test "T-Head memory types are confined to leaves and preserve the PPN" {
    const t = std.testing;
    const page = PhysAddr.fromInt(0x8123_4000);
    try t.expectEqual(0, Descriptors.encode(page, .kernel_rw, 0) >> 60);
    initMemoryAttributes(true);
    defer initMemoryAttributes(false);
    const normal = Descriptors.encode(page, .kernel_rw, 0);
    const device = Descriptors.encode(page, .kernel_mmio, 0);
    try t.expectEqual(7, normal >> 60);
    try t.expectEqual(9, device >> 60);
    try t.expectEqual(page, Descriptors.address(device));
    try t.expectEqual(page, Descriptors.address(normal));
    try t.expectEqual(0, Descriptors.branch(page, false) >> 60);
    try t.expect(Descriptors.decode(device).device);
    try t.expect(!Descriptors.decode(normal).device);
}
