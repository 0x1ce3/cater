//! Layer 0 page-table walker for 4 KiB tables with 512 entries per level.
//! The owning VM lock serializes edits. The CPU backend publishes descriptors,
//! invalidates translations and chooses how kernel mappings are shared.

const std = @import("std");
const mmu = @import("mmu.zig");
const PhysAddr = mmu.PhysAddr;
const VirtAddr = mmu.VirtAddr;
const MapError = mmu.MapError;

fn index(va: VirtAddr, level: u8) usize {
    const shift: u6 = @intCast(12 + level * 9);
    return (va.value >> shift) & 511;
}

/// Bind the common tree operations to one CPU's descriptor format and barriers.
pub fn PageTable(comptime Backend: type) type {
    return struct {
        const Root = @This();

        root_phys: PhysAddr,
        levels: u8,
        user: bool = false,

        /// Allocate a kernel root. The allocator must return zero-filled pages.
        pub fn create(levels: u8, alloc: mmu.FrameAllocFn) MapError!Root {
            if (levels < 3 or levels > 5) return error.InvalidAddress;
            return .{ .root_phys = alloc() orelse return error.OutOfMemory, .levels = levels };
        }

        /// Unified translation regimes share the upper half of the kernel root.
        pub fn createUser(kernel: Root, alloc: mmu.FrameAllocFn) MapError!Root {
            var root = try create(kernel.levels, alloc);
            root.user = true;
            if (!Backend.split_roots) {
                @memcpy(root.root_phys.toManyPtr(u64)[256..512], kernel.root_phys.toManyPtr(u64)[256..512]);
            }
            return root;
        }

        /// Release private tables after the last CPU and all user leaves detach.
        pub fn destroyUser(self: Root, free: mmu.FrameFreeFn) void {
            std.debug.assert(self.user);
            freeTables(self.root_phys, self.levels - 1, if (Backend.split_roots) 512 else 256, free);
        }

        fn freeTables(pa: PhysAddr, level: u8, count: usize, free: mmu.FrameFreeFn) void {
            if (level != 0) {
                for (pa.toManyPtr(u64)[0..count]) |entry| {
                    if (Backend.valid(entry) and !Backend.leaf(entry, level))
                        freeTables(Backend.address(entry), level - 1, 512, free);
                }
            }
            free(pa);
        }

        fn walk(self: Root, va: VirtAddr, target: u8, alloc: ?mmu.FrameAllocFn) MapError!*u64 {
            if (target >= self.levels) return error.UnsupportedPageSize;
            var table = self.root_phys;
            var level = self.levels - 1;
            while (level > target) : (level -= 1) {
                const slot = &table.toManyPtr(u64)[index(va, level)];
                const entry = slot.*;
                if (!Backend.valid(entry)) {
                    const supply = alloc orelse return error.NotMapped;
                    table = supply() orelse return error.OutOfMemory;
                    Backend.publish(slot, Backend.branch(table, self.user));
                } else {
                    if (Backend.leaf(entry, level))
                        return if (alloc != null) error.AlreadyMapped else error.UnsupportedPageSize;
                    table = Backend.address(entry);
                }
            }
            return &table.toManyPtr(u64)[index(va, level)];
        }

        /// Reserve all branches so the next 4 KiB replacement cannot run out of memory.
        pub fn prepare4k(self: Root, va: VirtAddr, alloc: mmu.FrameAllocFn) MapError!void {
            if (!va.isAligned(4096)) return error.InvalidAlignment;
            _ = try self.walk(va, 0, alloc);
        }

        /// Install a new aligned leaf without replacing any existing mapping.
        pub fn map(self: Root, va: VirtAddr, pa: PhysAddr, size: mmu.PageSize, flags: mmu.PageFlags, alloc: mmu.FrameAllocFn) MapError!void {
            if (!va.isAligned(@backingInt(size)) or !pa.isAligned(@backingInt(size))) return error.InvalidAlignment;
            const level: u8 = switch (size) {
                .size_4k => 0,
                .size_2m => 1,
                .size_1g => 2,
            };
            const slot = try self.walk(va, level, alloc);
            if (Backend.valid(slot.*)) return error.AlreadyMapped;
            Backend.publish(slot, Backend.encode(pa, flags, level));
        }

        fn existing(self: Root, va: VirtAddr) MapError!*u64 {
            if (!va.isAligned(4096)) return error.InvalidAlignment;
            const slot = try self.walk(va, 0, null);
            if (!Backend.valid(slot.*)) return error.NotMapped;
            return slot;
        }

        /// Remove a base page. The VM owner handles shared invalidation before reuse.
        pub fn unmap4k(self: Root, va: VirtAddr) MapError!PhysAddr {
            const slot = try self.existing(va);
            const old = Backend.address(slot.*);
            Backend.replace(slot, va, 0);
            return old;
        }

        /// Replace an existing base page using the CPU's update protocol.
        pub fn remap4k(self: Root, va: VirtAddr, pa: PhysAddr, flags: mmu.PageFlags) MapError!void {
            if (!pa.isAligned(4096)) return error.InvalidAlignment;
            const slot = try self.existing(va);
            Backend.replace(slot, va, Backend.encode(pa, flags, 0));
        }

        /// Inspect a mapping at any supported leaf size.
        pub fn queryLeaf(self: Root, va: VirtAddr) ?mmu.LeafMapping {
            var table = self.root_phys;
            var level = self.levels - 1;
            while (true) {
                const entry = table.toManyPtr(u64)[index(va, level)];
                if (!Backend.valid(entry)) return null;
                table = Backend.address(entry);
                if (Backend.leaf(entry, level)) return .{
                    .phys = table,
                    .flags = Backend.decode(entry),
                    .size = switch (level) {
                        0 => .size_4k,
                        1 => .size_2m,
                        2 => .size_1g,
                        else => return null,
                    },
                };
                if (level == 0) return null;
                level -= 1;
            }
        }

        /// Inspect only base pages, excluding covering large mappings.
        pub fn queryLeaf4k(self: Root, va: VirtAddr) ?mmu.LeafMapping {
            const result = self.queryLeaf(va) orelse return null;
            return if (result.size == .size_4k) result else null;
        }

        /// Translate an address, preserving its byte offset into the leaf.
        pub fn translate(self: Root, va: VirtAddr) ?PhysAddr {
            const result = self.queryLeaf(va) orelse return null;
            return result.phys.add(va.value & (@backingInt(result.size) - 1));
        }

        /// Switch address spaces before the outgoing stack can be reclaimed.
        pub fn activate(self: Root) void {
            Backend.activate(self);
        }

        /// Check the local CPU's translation context while migration is disabled.
        pub fn isActive(self: Root) bool {
            return Backend.isActive(self);
        }
    };
}
