//! Layer 3 process-owned file ranges. AddressSpace.mapping_mutex protects
//! live range changes, page faults and fork snapshots. Writeback happens in
//! thread context, outside page-table, handle and process-table spinlocks.

const std = @import("std");
const mm = @import("../memory/address_space.zig");
const vnode = @import("../fs/vfs/vnode.zig");
const Range = struct {
    base: u64,
    end: u64,
    offset: u64,
    pages: *vnode.FilePages,
    writable: bool,

    fn overlaps(self: Range, start: u64, end: u64) bool {
        return self.base < end and self.end > start;
    }
};

/// A page-rounded mapping ends before user_va_max without wrapping.
pub fn endOf(start: u64, length: u64) error{InvalidRange}!u64 {
    if (start < mm.user_va_min or start % mm.page_size != 0 or length == 0 or
        start >= mm.user_va_max or length > mm.user_va_max - start) return error.InvalidRange;
    return std.mem.alignForward(u64, start + length, mm.page_size);
}

/// One reference per contiguous shared range. Private mappings need only
/// the physical page references held by the address space.
pub const FileMappings = struct {
    ranges: std.ArrayList(Range) = .empty,

    /// Split and fork each retain an independent claim on the same pages.
    pub fn clone(self: *FileMappings, allocator: std.mem.Allocator, parent: *const FileMappings) !void {
        try self.ranges.appendSlice(allocator, parent.ranges.items);
        for (self.ranges.items) |r| r.pages.retain();
    }

    /// Caller has already synchronized writable ranges or cancelled a fork.
    pub fn clear(self: *FileMappings, space: *mm.AddressSpace) void {
        for (self.ranges.items) |r| {
            r.pages.pager.detach(space, r.base, r.end);
            r.pages.release(r.pages);
        }
        self.ranges.deinit(space.allocator);
        self.* = .{};
    }

    /// Acquire the backing first, then install the range without allocating
    /// metadata after the page table has changed.
    pub fn map(self: *FileMappings, space: *mm.AddressSpace, node: *vnode.Vnode, offset: u64, length: usize, writable: bool, budget: mm.Budget) !u64 {
        const share = node.ops.share orelse return error.NoDevice;
        try self.ranges.ensureUnusedCapacity(space.allocator, 1);
        const pages = try share(node);
        errdefer pages.release(pages);
        const va = try space.reserveFile(&pages.pager, offset, length, writable, budget);
        self.ranges.appendAssumeCapacity(.{
            .base = va,
            .end = std.mem.alignForward(u64, va + length, mm.page_size),
            .offset = offset,
            .pages = pages,
            .writable = writable,
        });
        return va;
    }

    /// An anonymous fixed map must not silently discard pending file writes.
    pub fn overlaps(self: *const FileMappings, start: u64, end: u64) bool {
        for (self.ranges.items) |r| if (r.overlaps(start, end)) return true;
        return false;
    }

    /// Translate a user range to potentially disjoint file offsets.
    pub fn sync(self: *const FileMappings, start: u64, end: u64) !void {
        for (self.ranges.items) |r| {
            if (!r.overlaps(start, end)) continue;
            const left = @max(start, r.base);
            try r.pages.sync(r.offset + (left - r.base), @min(end, r.end) - left);
        }
    }

    /// Preserve other ranges on exit even if one device failed.
    pub fn finish(self: *FileMappings, space: *mm.AddressSpace) void {
        for (self.ranges.items) |r| {
            if (r.writable) r.pages.sync(r.offset, r.end - r.base) catch |err| {
                @import("../core/diagnostics/log.zig").err(.proc, "file writeback on exit failed ({s})", .{@errorName(err)});
            };
        }
        self.clear(space);
    }

    /// Flush before cutting the mapping. Failure keeps it available for retry.
    pub fn unmap(self: *FileMappings, space: *mm.AddressSpace, start: u64, len: u64) !void {
        const end = try endOf(start, len);
        for (self.ranges.items) |r| {
            if (start > r.base and end < r.end) {
                try self.ranges.ensureUnusedCapacity(space.allocator, 1);
                break;
            }
        }
        try self.sync(start, end);
        // Drop translations before the VMA cut. On metadata allocation
        // failure the original view is still valid and can fault back in.
        for (self.ranges.items) |r| {
            if (r.overlaps(start, end)) r.pages.pager.detach(space, @max(start, r.base), @min(end, r.end));
        }
        try space.unmapRange(start, len);
        var index: usize = 0;
        while (index < self.ranges.items.len) {
            const r = self.ranges.items[index];
            if (r.overlaps(start, end)) {
                if (start <= r.base and end >= r.end) {
                    _ = self.ranges.swapRemove(index);
                    r.pages.release(r.pages);
                    continue;
                }
                if (start > r.base) self.ranges.items[index].end = start;
                if (end < r.end) {
                    var right = r;
                    right.base = end;
                    right.offset += end - r.base;
                    if (start > r.base) {
                        r.pages.retain();
                        self.ranges.appendAssumeCapacity(right);
                    } else self.ranges.items[index] = right;
                }
            }
            index += 1;
        }
    }
};
