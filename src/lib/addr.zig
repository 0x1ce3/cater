//! Layer 0 physical and virtual address types. Boot sets the HHDM base
//! once before publishing it to the other CPUs.
//!
//! Prevents accidental interchange of physical and virtual integers and
//! centralizes Higher-Half Direct Map (HHDM) pointer conversions across all
//! 64-bit architectures.

const std = @import("std");
const align_util = @import("align.zig");

/// Base 4 KiB hardware page size.
pub const page_size: usize = align_util.page_size;

/// Log2 of `page_size`.
pub const page_shift: u6 = align_util.page_shift;

/// Global HHDM offset initialized once during early boot before MMU/PMM setup.
var global_hhdm_offset: u64 = 0;

/// Records the active Higher-Half Direct Map base offset from `BootInfo`.
pub fn setHhdmOffset(offset: u64) void {
    std.debug.assert(offset != 0);
    global_hhdm_offset = offset;
}

/// Returns the active Higher-Half Direct Map base offset.
pub inline fn hhdmOffset() u64 {
    std.debug.assert(global_hhdm_offset != 0);
    return global_hhdm_offset;
}

/// Distinct wrapper representing a 64-bit physical address.
pub const PhysAddr = struct {
    value: u64,

    /// Constructs a `PhysAddr` from a raw 64-bit integer.
    pub inline fn fromInt(raw: u64) PhysAddr {
        return .{ .value = raw };
    }

    /// Returns true if the address is zero (null physical address).
    pub inline fn isNull(self: PhysAddr) bool {
        return self.value == 0;
    }

    /// Returns true if aligned to `alignment` (power of two).
    pub inline fn isAligned(self: PhysAddr, alignment: usize) bool {
        return align_util.isAligned(@intCast(self.value), alignment);
    }

    /// Rounds down to the nearest multiple of `alignment`.
    pub inline fn alignDown(self: PhysAddr, alignment: usize) PhysAddr {
        return .{ .value = align_util.alignDown(@intCast(self.value), alignment) };
    }

    /// Rounds up to the nearest multiple of `alignment`.
    pub inline fn alignUp(self: PhysAddr, alignment: usize) PhysAddr {
        return .{ .value = align_util.alignUp(@intCast(self.value), alignment) };
    }

    /// Adds a byte offset.
    pub inline fn add(self: PhysAddr, offset: u64) PhysAddr {
        return .{ .value = self.value + offset };
    }

    /// Converts this physical address to its 4 KiB page frame number (PFN).
    pub inline fn toPfn(self: PhysAddr) usize {
        return @intCast(self.value >> page_shift);
    }

    /// Constructs a page-aligned physical address from a page frame number (PFN).
    pub inline fn fromPfn(pfn: usize) PhysAddr {
        return .{ .value = @as(u64, pfn) << page_shift };
    }

    /// Translates this physical address into its HHDM virtual address using an explicit offset.
    pub inline fn toVirtWithOffset(self: PhysAddr, hhdm_offset: u64) VirtAddr {
        return .{ .value = self.value + hhdm_offset };
    }

    /// Translates this physical address into its HHDM virtual address using the global HHDM offset.
    pub inline fn toVirt(self: PhysAddr) VirtAddr {
        return self.toVirtWithOffset(hhdmOffset());
    }

    /// Translates this physical address into a typed pointer via the global HHDM window.
    pub inline fn toPtr(self: PhysAddr, comptime T: type) *T {
        return @ptrFromInt(@as(usize, @intCast(self.toVirt().value)));
    }

    /// Translates this physical address into a typed many-item pointer via the global HHDM window.
    pub inline fn toManyPtr(self: PhysAddr, comptime T: type) [*]T {
        return @ptrFromInt(@as(usize, @intCast(self.toVirt().value)));
    }
};

/// Distinct wrapper representing a 64-bit canonical virtual address.
pub const VirtAddr = struct {
    value: u64,

    /// Constructs a `VirtAddr` from a raw 64-bit integer.
    pub inline fn fromInt(raw: u64) VirtAddr {
        return .{ .value = raw };
    }

    /// Constructs a `VirtAddr` from any pointer.
    pub inline fn fromPtr(ptr: anytype) VirtAddr {
        return .{ .value = @intFromPtr(ptr) };
    }

    /// Returns true if the address is zero.
    pub inline fn isNull(self: VirtAddr) bool {
        return self.value == 0;
    }

    /// Returns true if aligned to `alignment` (power of two).
    pub inline fn isAligned(self: VirtAddr, alignment: usize) bool {
        return align_util.isAligned(@intCast(self.value), alignment);
    }

    /// Rounds down to the nearest multiple of `alignment`.
    pub inline fn alignDown(self: VirtAddr, alignment: usize) VirtAddr {
        return .{ .value = align_util.alignDown(@intCast(self.value), alignment) };
    }

    /// Rounds up to the nearest multiple of `alignment`.
    pub inline fn alignUp(self: VirtAddr, alignment: usize) VirtAddr {
        return .{ .value = align_util.alignUp(@intCast(self.value), alignment) };
    }

    /// Adds a byte offset.
    pub inline fn add(self: VirtAddr, offset: u64) VirtAddr {
        return .{ .value = self.value + offset };
    }

    /// Converts an HHDM virtual address back to its physical address using an explicit offset.
    pub inline fn toPhysFromHhdmWithOffset(self: VirtAddr, hhdm_offset: u64) PhysAddr {
        std.debug.assert(self.value >= hhdm_offset);
        return .{ .value = self.value - hhdm_offset };
    }

    /// Converts an HHDM virtual address back to its physical address using the global HHDM offset.
    pub inline fn toPhysFromHhdm(self: VirtAddr) PhysAddr {
        return self.toPhysFromHhdmWithOffset(hhdmOffset());
    }

    /// Casts this virtual address to a typed pointer.
    pub inline fn toPtr(self: VirtAddr, comptime T: type) *T {
        return @ptrFromInt(@as(usize, @intCast(self.value)));
    }

    /// Casts this virtual address to a typed many-item pointer.
    pub inline fn toManyPtr(self: VirtAddr, comptime T: type) [*]T {
        return @ptrFromInt(@as(usize, @intCast(self.value)));
    }
};

test "PhysAddr and VirtAddr HHDM conversions and alignment" {
    const testing = std.testing;
    const hhdm: u64 = 0xFFFF_8000_0000_0000;
    setHhdmOffset(hhdm);

    const pa = PhysAddr.fromInt(0x8020_1234);
    try testing.expect(!pa.isAligned(page_size));
    try testing.expectEqual(@as(u64, 0x8020_1000), pa.alignDown(page_size).value);
    try testing.expectEqual(@as(u64, 0x8020_2000), pa.alignUp(page_size).value);
    try testing.expectEqual(@as(usize, 0x80201), pa.toPfn());
    try testing.expectEqual(@as(u64, 0x8020_1000), PhysAddr.fromPfn(0x80201).value);

    const va = pa.toVirt();
    try testing.expectEqual(hhdm + 0x8020_1234, va.value);
    try testing.expectEqual(pa.value, va.toPhysFromHhdm().value);
}
