//! Layer 3 freestanding library runtime. Each allocation carries its own
//! size. No ambient mount, mutable allocator binding or task-local state.

const std = @import("std");
const builtin = @import("builtin");
const header = 16;

fn allocator() std.mem.Allocator {
    if (builtin.os.tag == .freestanding) return @import("../../mm/slab.zig").allocator();
    if (builtin.is_test) return std.testing.allocator;
    return std.heap.smp_allocator;
}

export fn ext4_user_malloc(size: usize) ?[*]u8 {
    const n = std.math.add(usize, header, size) catch return null;
    const raw = allocator().alignedAlloc(u8, .@"16", n) catch return null;
    std.mem.writeInt(usize, raw[0..8], n, .little);
    return raw.ptr + header;
}

fn allocation(ptr: [*]u8) []align(header) u8 {
    const raw: [*]align(header) u8 = @alignCast(ptr - header);
    return raw[0..std.mem.readInt(usize, raw[0..8], .little)];
}

export fn ext4_user_free(memory: ?[*]u8) void {
    if (memory) |ptr| allocator().free(allocation(ptr));
}

export fn ext4_user_calloc(count: usize, size: usize) ?[*]u8 {
    const n = std.math.mul(usize, count, size) catch return null;
    const ptr = ext4_user_malloc(n) orelse return null;
    @memset(ptr[0..n], 0);
    return ptr;
}

export fn ext4_user_realloc(memory: ?[*]u8, size: usize) ?[*]u8 {
    if (size == 0) {
        ext4_user_free(memory);
        return null;
    }
    const next = ext4_user_malloc(size) orelse return null;
    if (memory) |ptr| {
        const n = @min(size, allocation(ptr).len - header);
        @memcpy(next[0..n], ptr[0..n]);
        ext4_user_free(ptr);
    }
    return next;
}

const Sort = struct {
    data: [*]u8,
    width: usize,
    compare: *const fn ([*]const u8, [*]const u8) callconv(.c) c_int,

    /// Compare two entries using the library's ordering.
    pub fn lessThan(self: Sort, a: usize, b: usize) bool {
        return self.compare(self.data + a * self.width, self.data + b * self.width) < 0;
    }

    /// Exchange two records without allocating in a directory split.
    pub fn swap(self: Sort, a: usize, b: usize) void {
        for (0..self.width) |i| std.mem.swap(u8, &self.data[a * self.width + i], &self.data[b * self.width + i]);
    }
};

export fn cater_fs_sort(data: [*]u8, count: usize, width: usize, compare: @FieldType(Sort, "compare")) void {
    std.sort.heapContext(0, count, Sort{ .data = data, .width = width, .compare = compare });
}
