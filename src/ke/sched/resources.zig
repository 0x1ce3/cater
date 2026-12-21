//! Layer 1 scheduler dependencies. The boot CPU publishes a single
//! read-only service table before creating idle threads or starting APs.
//! No allocation, blocking operation or device callback occurs during a switch.

const std = @import("std");
const hal = @import("../../hal/hal.zig");
const addr = @import("../../lib/addr.zig");

const StackError = hal.mmu_types.MapError || error{ OutOfVirtualSpace, InvalidSize, InvalidRange, NotFound };

/// The allocator and kernel page table remain valid for the entire boot.
/// Stack callbacks run without a queue lock and own the mapping lifetime.
pub const Services = struct {
    allocator: std.mem.Allocator,
    root: hal.Mmu.PageTableRoot,
    map_stack: *const fn (size: usize, guard: usize) StackError!addr.VirtAddr,
    unmap_stack: *const fn (base: addr.VirtAddr, guard: usize) void,
    init_secondary: *const fn (arch_id: u64) void,
};

var active: std.atomic.Value(?*const Services) = .init(null);

/// Install a boot-lifetime binding once. Replacing active stack providers
/// would pair allocations with an unrelated unmap operation.
pub fn install(binding: *const Services) void {
    if (active.cmpxchgStrong(null, binding, .release, .monotonic) != null)
        @panic("scheduler services already initialized");
}

/// Read the immutable provider shared by the boot and secondary CPUs.
pub inline fn get() *const Services {
    return active.load(.acquire) orelse @panic("scheduler services unavailable");
}
