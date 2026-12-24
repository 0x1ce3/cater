//! Layer 2 accounting for user mappings. Each VMA owns its entire
//! page-rounded range, including sparse or inaccessible pages. The VM
//! lock serializes projection and publication of the next totals.

const std = @import("std");
const page = @import("addr.zig").page_size;

/// Default reservation for the initial user stack, in bytes.
pub const default_stack = 64 * 1024;
/// Bound the size of the eagerly backed initial stack.
pub const max_stack = 1024 * 1024;

/// Disjoint subcategories of a process's mapped address space.
pub const Kind = enum { other, data, stack };

/// Page-rounded byte counts. Resident pages are tracked separately by
/// the page table because faults and eviction can change them at any time.
pub const Usage = struct {
    mapped: u64 = 0,
    data: u64 = 0,
    stack: u64 = 0,

    /// Measure one range with uniform sharing and protection.
    pub fn range(bytes: u64, kind: Kind) Usage {
        std.debug.assert(bytes % page == 0);
        return .{
            .mapped = bytes,
            .data = if (kind == .data) bytes else 0,
            .stack = if (kind == .stack) bytes else 0,
        };
    }

    /// Accumulate disjoint parts of the bounded user address space.
    pub fn plus(self: Usage, part: Usage) Usage {
        return .{ .mapped = self.mapped + part.mapped, .data = self.data + part.data, .stack = self.stack + part.stack };
    }

    /// Account for a partial unmap or a change in classification.
    pub fn minus(self: Usage, part: Usage) Usage {
        return .{ .mapped = self.mapped - part.mapped, .data = self.data - part.data, .stack = self.stack - part.stack };
    }
};

/// The caller supplies its own ceilings even when vfork shares the image.
pub const Budget = struct {
    mapped: u64 = std.math.maxInt(u64),
    data: u64 = std.math.maxInt(u64),
    stack: u64 = default_stack,

    /// A newly launched image uses whole pages and a separate guard.
    pub fn stackBytes(self: Budget) error{StackOverflow}!usize {
        const size = std.mem.alignBackward(u64, @min(self.stack, max_stack), page);
        if (size == 0) return error.StackOverflow;
        return size;
    }

    /// A lower ceiling never revokes existing mappings. Charge only net
    /// growth, so replacement and permission changes can free capacity.
    pub fn project(self: Budget, before: Usage, removed: Usage, added: Usage) error{OutOfMemory}!Usage {
        const after = before.minus(removed).plus(added);
        if (after.mapped > before.mapped and after.mapped > self.mapped) return error.OutOfMemory;
        if (after.data > before.data and after.data > self.data) return error.OutOfMemory;
        if (after.stack > before.stack and after.stack > self.stack) return error.OutOfMemory;
        return after;
    }
};

test "replacements account for just the overlapped data and address ranges" {
    const t = std.testing;
    const data = Usage.range(2 * page, .data);
    const other = Usage.range(page, .other);
    const original = data.plus(other);
    const caps = Budget{ .mapped = 4 * page - 1, .data = 2 * page };
    try t.expectError(error.OutOfMemory, caps.project(original, .{}, other));
    try t.expectError(error.OutOfMemory, caps.project(original, other, Usage.range(page, .data)));
    try t.expectEqual(original, try caps.project(original, data, data));
    const lowered = Budget{ .mapped = 1, .data = 0 };
    const freed = try lowered.project(original, data, other);
    try t.expectEqual(2 * page, freed.mapped);
    try t.expectEqual(0, freed.data);
    try t.expectError(error.OutOfMemory, lowered.project(freed, other, Usage.range(page, .data)));
}

test "stack pages count toward address space separately from private data" {
    const t = std.testing;
    const caps = Budget{ .mapped = 3 * page, .data = 0, .stack = 2 * page + 37 };
    const stack = Usage.range(try caps.stackBytes(), .stack);
    const image = try caps.project(stack, .{}, Usage.range(page, .other));
    try t.expectEqual(2 * page, image.stack);
    try t.expectEqual(0, image.data);
    try t.expectError(error.OutOfMemory, caps.project(stack, .{}, Usage.range(page, .stack)));
    try t.expectError(error.StackOverflow, (Budget{ .stack = page - 1 }).stackBytes());
    try t.expectEqual(default_stack, try (Budget{}).stackBytes());
    try t.expectEqual(max_stack, try (Budget{ .stack = std.math.maxInt(u64) }).stackBytes());
}
