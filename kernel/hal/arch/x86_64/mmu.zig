//! Layer 0 long-mode page descriptors. The address-space lock protects edits.
//! Kernel top-level entries are shared. PGE and PCID stay disabled so every
//! CR3 reload also invalidates cached translations of shared kernel pages.

const std = @import("std");
const types = @import("../../mmu.zig");
const PhysAddr = types.PhysAddr;
const Flags = types.PageFlags;

/// Typed VA for local or broadcast invalidations.
pub const VirtAddr = types.VirtAddr;
/// Common page walker with x86-64 permissions and invalidation.
pub const PageTableRoot = @import("../../page_table.zig").PageTable(Descriptors);
/// Allocate the kernel's top-level map.
pub const createRoot = PageTableRoot.create;
/// Inherit the shared top half from the kernel.
pub const createUserRoot = PageTableRoot.createUser;
/// Release only the detached private subtree.
pub const destroyUserRoot = PageTableRoot.destroyUser;

const present = 1;
const writable = 2;
const user = 4;
const uncached = 24;
const huge = 128;
const global = 256;
const cow = 512;
const framebuffer = 1024;
const nx = 1 << 63;
const address_mask = 0x000f_ffff_ffff_f000;

const Descriptors = struct {
    /// A single CR3 names the full process address space.
    pub const split_roots = false;

    /// Only present descriptors participate in the hardware walk.
    pub inline fn valid(entry: u64) bool {
        return entry & present != 0;
    }

    /// Page-size bits terminate nonterminal walks.
    pub inline fn leaf(entry: u64, level: u8) bool {
        return level == 0 or entry & huge != 0;
    }

    /// Strip permissions including accessed, dirty and execute-disable.
    pub inline fn address(entry: u64) PhysAddr {
        return .fromInt(entry & address_mask);
    }

    /// Upper-level restrictions are cumulative on x86.
    pub inline fn branch(pa: PhysAddr, private: bool) u64 {
        return pa.value | present | writable | @as(u64, if (private) user else 0);
    }

    /// Write-back RAM and uncacheable MMIO use the default PAT layout.
    pub fn encode(pa: PhysAddr, flags: Flags, level: u8) u64 {
        var value = pa.value | present;
        if (level != 0) value |= huge;
        if (flags.writable) value |= writable;
        if (flags.user) value |= user;
        if (flags.global) value |= global;
        if (flags.device or flags.framebuffer) value |= uncached;
        if (flags.framebuffer) value |= framebuffer;
        if (flags.cow) value |= cow;
        if (!flags.executable) value |= nx;
        return value;
    }

    /// Recover the policy independently of hardware access history.
    pub fn decode(entry: u64) Flags {
        return .{
            .writable = entry & writable != 0,
            .executable = entry & nx == 0,
            .user = entry & user != 0,
            .global = entry & global != 0,
            .cow = entry & cow != 0,
            .device = entry & (uncached | framebuffer) == uncached,
            .framebuffer = entry & framebuffer != 0,
        };
    }

    /// Publish fully initialized tables and frames to hardware walkers.
    pub inline fn publish(slot: *u64, entry: u64) void {
        @atomicStore(u64, slot, entry, .release);
    }

    /// The VM owner handles any remote users after the local replacement.
    pub inline fn replace(slot: *u64, va: VirtAddr, entry: u64) void {
        publish(slot, entry);
        flushLocal(va);
    }

    /// Install the process root and flush all non-PCID translations.
    pub fn activate(root: PageTableRoot) void {
        loadRoot(root.root_phys);
    }

    /// Compare the current CR3 with the selected process root.
    pub fn isActive(root: PageTableRoot) bool {
        return current().value == root.root_phys.value;
    }
};

fn current() PhysAddr {
    return .fromInt(asm volatile ("mov %%cr3, %[addr]"
        : [addr] "=r" (-> u64),
    ));
}

fn loadRoot(pa: PhysAddr) void {
    asm volatile ("mov %[addr], %%cr3"
        :
        : [addr] "r" (pa.value),
        : .{ .memory = true });
}

/// Drop a single local translation of any page size.
pub fn flushLocal(va: VirtAddr) void {
    asm volatile ("invlpg (%[addr])"
        :
        : [addr] "r" (va.value),
        : .{ .memory = true });
}

/// Invalidate every local translation after bulk changes to a process root.
pub fn flushLocalAll() void {
    loadRoot(current());
}

/// Retire local and remote translations before the owner frees a frame.
pub fn flushShared(_: VirtAddr, _: usize) void {
    loadRoot(current());
    @import("apic.zig").shootdown();
}

test "long-mode page permissions survive hardware accessed and dirty bits" {
    const pa = PhysAddr.fromInt(0x3345_6000);
    for ([_]Flags{ .kernel_rx, .kernel_ro, .kernel_rw, .kernel_mmio, .user_rw, .user_ro, .user_rx, .{ .user = true, .cow = true }, .{ .framebuffer = true } }) |flags| {
        const pte = Descriptors.encode(pa, flags, 0) | 0x60;
        try std.testing.expectEqual(flags, Descriptors.decode(pte));
        try std.testing.expectEqual(pa, Descriptors.address(pte));
        try std.testing.expect(Descriptors.leaf(pte, 0));
        const table = Descriptors.branch(pa, flags.user);
        try std.testing.expect(!Descriptors.leaf(table, 1));
        try std.testing.expectEqual(flags.user, table & user != 0);
    }
    try std.testing.expect(Descriptors.leaf(Descriptors.encode(.fromInt(0), .kernel_rw, 1), 1));
}
