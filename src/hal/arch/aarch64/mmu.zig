//! Layer 0 AArch64 stage-1 translations. TTBR1 is shared by all tasks.
//! Only the VM owner edits a tree. A live replacement uses break-before-make
//! and an inner-shareable invalidation before reusing the descriptor.

const std = @import("std");
const types = @import("../../mmu.zig");
const PhysAddr = types.PhysAddr;
const PageFlags = types.PageFlags;

/// Address used by local and shared TLB invalidation.
pub const VirtAddr = types.VirtAddr;
/// Four-level tables with separate TTBR0 and TTBR1 roots.
pub const PageTableRoot = @import("../../page_table.zig").PageTable(Descriptors);
/// Allocate the initial kernel tree before starting other CPUs.
pub const createRoot = PageTableRoot.create;
/// Allocate an empty TTBR0 tree without copying kernel descriptors.
pub const createUserRoot = PageTableRoot.createUser;
/// Release a detached EL0 tree.
pub const destroyUserRoot = PageTableRoot.destroyUser;

const pa_mask: u64 = 0x0000_ffff_ffff_f000;
const user_access = 1 << 6;
const read_only = 1 << 7;
const inner_shareable = 3 << 8;
const accessed = 1 << 10;
const non_global = 1 << 11;
const pxn = 1 << 53;
const uxn = 1 << 54;
const cow = 1 << 55;
const attr_fb = 1 << 2;
const attr_device = 2 << 2;

const Descriptors = struct {
    /// TTBR1 remains active during every userspace switch.
    pub const split_roots = true;

    /// Check the descriptor's validity bit.
    pub inline fn valid(entry: u64) bool {
        return entry & 1 != 0;
    }

    /// A page is a level-zero leaf. Larger leaves are block descriptors.
    pub inline fn leaf(entry: u64, level: u8) bool {
        return level == 0 or entry & 2 == 0;
    }

    /// Remove high attributes and low type bits.
    pub inline fn address(entry: u64) PhysAddr {
        return PhysAddr.fromInt(entry & pa_mask);
    }

    /// Permissions are enforced at the leaf.
    pub inline fn branch(pa: PhysAddr, _: bool) u64 {
        return pa.value | 3;
    }

    /// Keep executable pages inaccessible to instruction fetch in the other EL.
    pub fn encode(pa: PhysAddr, flags: PageFlags, level: u8) u64 {
        var value = pa.value | accessed | inner_shareable | @as(u64, if (level == 0) 3 else 1);
        if (flags.device) value |= attr_device;
        if (flags.framebuffer) value |= attr_fb;
        if (flags.user) value |= user_access;
        if (!flags.writable) value |= read_only;
        if (!flags.global) value |= non_global;
        if (flags.user or !flags.executable) value |= pxn;
        if (!flags.user or !flags.executable) value |= uxn;
        if (flags.cow) value |= cow;
        return value;
    }

    /// Decode access rights relative to the owning privilege level.
    pub fn decode(entry: u64) PageFlags {
        const user = entry & user_access != 0;
        return .{
            .writable = entry & read_only == 0,
            .executable = if (user) entry & uxn == 0 else entry & pxn == 0,
            .global = entry & non_global == 0,
            .user = user,
            .device = entry & 28 == attr_device,
            .framebuffer = entry & 28 == attr_fb,
            .cow = entry & cow != 0,
        };
    }

    /// Publish prior frame initialization before the hardware walker can observe it.
    pub inline fn publish(slot: *u64, entry: u64) void {
        @atomicStore(u64, slot, entry, .release);
        asm volatile ("dsb ishst" ::: .{ .memory = true });
    }

    /// Prevent simultaneous translations of one virtual address to different frames.
    pub fn replace(slot: *u64, va: VirtAddr, entry: u64) void {
        @atomicStore(u64, slot, 0, .release);
        invalidate(va, true);
        if (entry != 0) publish(slot, entry);
    }

    /// Compare the address of the active private root. Zero means kernel-only.
    pub fn isActive(root: PageTableRoot) bool {
        const active = asm volatile ("mrs %[r], ttbr0_el1"
            : [r] "=r" (-> u64),
        );
        return active == (if (root.user) root.root_phys.value else 0);
    }

    /// Invalidate ASID zero on every change. The kernel-only context disables
    /// low-address walks entirely, including during secondary CPU startup.
    pub fn activate(root: PageTableRoot) void {
        var tcr = asm volatile ("mrs %[r], tcr_el1"
            : [r] "=r" (-> u64),
        );
        const epd0: u64 = 1 << 7;
        if (root.user) {
            tcr &= ~epd0;
        } else {
            tcr |= epd0;
            const mair = asm volatile ("mrs %[r], mair_el1"
                : [r] "=r" (-> u64),
            );
            // Retain the two cache policies negotiated with the bootloader.
            asm volatile ("msr mair_el1, %[v]"
                :
                : [v] "r" ((mair & 0xffff) | 0x04_0000),
                : .{ .memory = true });
            asm volatile ("dsb ishst\n msr ttbr1_el1, %[root]"
                :
                : [root] "r" (root.root_phys.value),
                : .{ .memory = true });
        }
        const private: u64 = if (root.user) root.root_phys.value else 0;
        asm volatile ("dsb ishst\n msr ttbr0_el1, %[root]\n msr tcr_el1, %[tcr]\n isb"
            :
            : [root] "r" (private),
              [tcr] "r" (tcr),
            : .{ .memory = true });
        flushLocalAll();
    }
};

fn invalidate(va: VirtAddr, comptime shared: bool) void {
    const op = if (shared) "vaae1is" else "vaae1";
    asm volatile ("dsb ishst\n tlbi " ++ op ++ ", %[page]\n dsb ish\n isb"
        :
        : [page] "r" ((va.value >> 12) & 0x0fff_ffff_ffff),
        : .{ .memory = true });
}

/// Snapshot both regimes with IRQs masked for a temporary firmware call.
pub fn currentRoot() PageTableRoot {
    const low = asm volatile ("mrs %[r], ttbr0_el1"
        : [r] "=r" (-> u64),
    );
    const high = asm volatile ("mrs %[r], ttbr1_el1"
        : [r] "=r" (-> u64),
    );
    return .{ .levels = 4, .user = low != 0, .root_phys = .fromInt(if (low == 0) high else low) };
}

/// Discard one local page at all ASIDs.
pub fn flushLocal(va: VirtAddr) void {
    invalidate(va, false);
}

/// Flush local non-global and global translations.
pub fn flushLocalAll() void {
    asm volatile ("dsb ishst\n tlbi vmalle1\n dsb ish\n isb" ::: .{ .memory = true });
}

/// Wait for all inner-shareable CPUs before the VM owner releases frames.
pub fn flushShared(start: VirtAddr, size: usize) void {
    if (size <= 4096) return invalidate(start, true);
    asm volatile ("dsb ishst\n tlbi vmalle1is\n dsb ish\n isb" ::: .{ .memory = true });
}

test "AArch64 leaves isolate execution and preserve memory attributes" {
    const pa = PhysAddr.fromInt(0x3456_7000);
    const t = std.testing;
    for ([_]PageFlags{ .kernel_rx, .kernel_ro, .kernel_rw, .kernel_mmio, .user_rw, .user_ro, .user_rx, .{ .user = true, .cow = true }, .{ .framebuffer = true } }) |flags| {
        const entry = Descriptors.encode(pa, flags, 0);
        try t.expectEqual(pa, Descriptors.address(entry));
        try t.expectEqual(flags, Descriptors.decode(entry));
        try t.expect(entry & (pxn | uxn) != 0);
        try t.expect(Descriptors.leaf(entry, 0));
        try t.expect(!Descriptors.leaf(Descriptors.branch(pa, flags.user), 1));
    }
    try t.expect(Descriptors.leaf(Descriptors.encode(.fromInt(0), .kernel_rw, 1), 1));
}
