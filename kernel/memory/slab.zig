//! Size-class Slab kernel heap allocator implementing `std.mem.Allocator`.
//!
//! Provides 8 power-of-two slab caches (`16, 32, 64, 128, 256, 512, 1024, 2048`
//! bytes) carved out of 4 KiB pages backed by the Buddy PMM. Requests larger
//! than 2048 bytes (or with alignment exceeding slab granularity) delegate
//! directly to multi-page Buddy blocks. Fully host-unit-testable via an
//! injectable `PageBackend`.

const std = @import("std");
const mem = std.mem;
const addr = @import("addr.zig");
const frame_mod = @import("frame.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;

/// Supported fixed slab size classes in bytes.
pub const size_classes = [_]usize{ 16, 32, 64, 128, 256, 512, 1024, 2048 };
const num_classes = size_classes.len;

/// Intrusive free-slot node stored inside unused slab objects.
const FreeSlot = struct {
    next: ?*FreeSlot,
};

/// Header stored at the base of each 4 KiB slab page for O(1) metadata lookup.
const SlabPageHeader = struct {
    magic: u32,
    class_index: u8,
    in_use: u16,
    capacity: u16,
    free_head: ?*FreeSlot,
    phys: PhysAddr,
    node: std.DoublyLinkedList.Node = .{},

    const expected_magic: u32 = 0x51AB_CA7E;
};

/// Injectable page backend allowing identical Slab code to run on HHDM PMM and host tests.
pub const PageBackend = struct {
    ctx: *anyopaque,
    allocPages: *const fn (ctx: *anyopaque, order: u8) ?[*]u8,
    freePages: *const fn (ctx: *anyopaque, ptr: [*]u8, order: u8) void,
};

/// Size-class Slab allocator engine (protected externally or via built-in SMP lock).
pub const SlabAllocator = struct {
    backend: PageBackend,
    partial_slabs: [num_classes]std.DoublyLinkedList = @splat(.{}),
    full_slabs: [num_classes]std.DoublyLinkedList = @splat(.{}),
    lock: std.atomic.Value(bool) = .init(false),
    irq_save: ?*const fn () usize = null,
    irq_restore: ?*const fn (usize) void = null,
    total_allocated_bytes: usize = 0,
    active_slab_pages: usize = 0,

    /// Initializes a `SlabAllocator` over `backend`.
    pub fn init(backend: PageBackend) SlabAllocator {
        return .{ .backend = backend };
    }

    /// Configures IRQ save/restore callbacks for SMP interrupt safety.
    pub fn setIrqHooks(self: *SlabAllocator, save_fn: *const fn () usize, restore_fn: *const fn (usize) void) void {
        self.irq_save = save_fn;
        self.irq_restore = restore_fn;
    }

    /// Returns a standard Zig 0.17.1 `std.mem.Allocator` backed by this slab engine.
    pub fn allocator(self: *SlabAllocator) mem.Allocator {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    const vtable = mem.Allocator.VTable{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn sizeClassFor(len: usize, align_bytes: usize) ?usize {
        const effective = @max(len, align_bytes);
        for (size_classes, 0..) |cls_size, idx| {
            if (effective <= cls_size) return idx;
        }
        return null;
    }

    fn orderForLarge(len: usize, align_bytes: usize) ?u8 {
        const effective = @max(len, align_bytes);
        var order: u8 = 0;
        while (order <= frame_mod.max_order) : (order += 1) {
            const bytes = page_size << @intCast(order);
            if (bytes >= effective) return order;
        }
        return null;
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: mem.Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self: *SlabAllocator = @ptrCast(@alignCast(ctx));
        const align_bytes = alignment.toByteUnits();

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        if (sizeClassFor(len, align_bytes)) |cls_idx| {
            const ptr = self.allocFromClass(cls_idx) orelse return null;
            self.total_allocated_bytes += size_classes[cls_idx];
            return ptr;
        }

        const order = orderForLarge(len, align_bytes) orelse return null;
        const page_ptr = self.backend.allocPages(self.backend.ctx, order) orelse return null;
        self.total_allocated_bytes += page_size << @intCast(order);
        return page_ptr;
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = ret_addr;
        const align_bytes = alignment.toByteUnits();
        if (sizeClassFor(memory.len, align_bytes)) |old_cls| {
            if (sizeClassFor(new_len, align_bytes)) |new_cls| {
                return old_cls == new_cls;
            }
            return false;
        }
        const old_order = orderForLarge(memory.len, align_bytes) orelse return false;
        const new_order = orderForLarge(new_len, align_bytes) orelse return false;
        return old_order == new_order;
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if (resizeFn(ctx, memory, alignment, new_len, ret_addr)) {
            return memory.ptr;
        }
        return null;
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: mem.Alignment, ret_addr: usize) void {
        _ = ret_addr;
        const self: *SlabAllocator = @ptrCast(@alignCast(ctx));
        const align_bytes = alignment.toByteUnits();

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        if (sizeClassFor(memory.len, align_bytes)) |cls_idx| {
            self.freeToClass(cls_idx, memory.ptr);
            self.total_allocated_bytes -|= size_classes[cls_idx];
            return;
        }

        const order = orderForLarge(memory.len, align_bytes) orelse unreachable;
        self.backend.freePages(self.backend.ctx, memory.ptr, order);
        self.total_allocated_bytes -|= page_size << @intCast(order);
    }

    fn allocFromClass(self: *SlabAllocator, cls_idx: usize) ?[*]u8 {
        const slab_hdr: *SlabPageHeader = if (self.partial_slabs[cls_idx].first) |node|
            @fieldParentPtr("node", node)
        else
            self.growSlab(cls_idx) orelse return null;

        const slot = slab_hdr.free_head orelse unreachable;
        slab_hdr.free_head = slot.next;
        slab_hdr.in_use += 1;

        if (slab_hdr.free_head == null) {
            self.partial_slabs[cls_idx].remove(&slab_hdr.node);
            self.full_slabs[cls_idx].prepend(&slab_hdr.node);
        }

        return @ptrCast(slot);
    }

    fn freeToClass(self: *SlabAllocator, cls_idx: usize, ptr: [*]u8) void {
        const page_base = @intFromPtr(ptr) & ~(page_size - 1);
        const slab_hdr: *SlabPageHeader = @ptrFromInt(page_base);
        std.debug.assert(slab_hdr.magic == SlabPageHeader.expected_magic);
        std.debug.assert(slab_hdr.class_index == cls_idx);
        std.debug.assert(slab_hdr.in_use > 0);

        const was_full = slab_hdr.free_head == null;
        const slot: *FreeSlot = @ptrCast(@alignCast(ptr));
        slot.next = slab_hdr.free_head;
        slab_hdr.free_head = slot;
        slab_hdr.in_use -= 1;

        if (was_full) {
            self.full_slabs[cls_idx].remove(&slab_hdr.node);
            self.partial_slabs[cls_idx].prepend(&slab_hdr.node);
        }

        // Reclaim completely empty slab pages back to the Buddy PMM when another partial slab exists.
        if (slab_hdr.in_use == 0 and slab_hdr.node.next != null) {
            self.partial_slabs[cls_idx].remove(&slab_hdr.node);
            slab_hdr.magic = 0;
            self.active_slab_pages -= 1;
            self.backend.freePages(self.backend.ctx, @ptrFromInt(page_base), 0);
        }
    }

    fn growSlab(self: *SlabAllocator, cls_idx: usize) ?*SlabPageHeader {
        const page_ptr = self.backend.allocPages(self.backend.ctx, 0) orelse return null;
        const page_addr = @intFromPtr(page_ptr);
        std.debug.assert((page_addr & (page_size - 1)) == 0);

        const obj_size = size_classes[cls_idx];
        const header_end = mem.alignForward(usize, @sizeOf(SlabPageHeader), obj_size);
        const capacity: u16 = @intCast((page_size - header_end) / obj_size);
        std.debug.assert(capacity > 0);

        const slab_hdr: *SlabPageHeader = @ptrCast(@alignCast(page_ptr));
        slab_hdr.* = .{
            .magic = SlabPageHeader.expected_magic,
            .class_index = @intCast(cls_idx),
            .in_use = 0,
            .capacity = capacity,
            .free_head = null,
            .phys = PhysAddr.fromInt(0),
            .node = .{},
        };

        // Chain objects from back to front so lower addresses allocate first.
        var idx: usize = capacity;
        while (idx > 0) {
            idx -= 1;
            const slot_addr = page_addr + header_end + idx * obj_size;
            const slot: *FreeSlot = @ptrFromInt(slot_addr);
            slot.next = slab_hdr.free_head;
            slab_hdr.free_head = slot;
        }

        self.partial_slabs[cls_idx].prepend(&slab_hdr.node);
        self.active_slab_pages += 1;
        return slab_hdr;
    }

    fn acquireLock(self: *SlabAllocator) usize {
        const saved = if (self.irq_save) |f| f() else 0;
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        return saved;
    }

    fn releaseLock(self: *SlabAllocator, saved_irq: usize) void {
        self.lock.store(false, .release);
        if (self.irq_restore) |f| f(saved_irq);
    }
};

// ---------------------------------------------------------------------------
// Global Kernel Heap Singleton backed by `mm.frame` via HHDM
// ---------------------------------------------------------------------------

var kernel_backend_dummy: u8 = 0;

fn kernelAllocPages(_: *anyopaque, order: u8) ?[*]u8 {
    const pa = frame_mod.allocPages(order) orelse return null;
    return pa.toManyPtr(u8);
}

fn kernelFreePages(_: *anyopaque, ptr: [*]u8, order: u8) void {
    const va = addr.VirtAddr.fromPtr(ptr);
    const pa = va.toPhysFromHhdm();
    frame_mod.freePages(pa, order);
}

var global_slab: SlabAllocator = SlabAllocator.init(.{
    .ctx = @ptrCast(&kernel_backend_dummy),
    .allocPages = kernelAllocPages,
    .freePages = kernelFreePages,
});

/// Configures IRQ safety hooks for the global kernel Slab heap.
pub fn initKernelHeap(save_fn: *const fn () usize, restore_fn: *const fn (usize) void) void {
    global_slab.setIrqHooks(save_fn, restore_fn);
}

/// Returns the global SMP-safe kernel heap `std.mem.Allocator`.
pub fn allocator() mem.Allocator {
    return global_slab.allocator();
}

/// Returns total active slab page count in the global kernel heap.
pub fn activeSlabPages() usize {
    const saved = global_slab.acquireLock();
    defer global_slab.releaseLock(saved);
    return global_slab.active_slab_pages;
}

test "slab allocator handles all size classes, large buddy fallback, alignment, and ArrayList growth" {
    const testing = std.testing;

    // Simulate a 4 MiB page-aligned physical arena backed by our real BuddyAllocator.
    const SimArena = struct {
        mem_buf: []align(page_size) u8,
        frames: []frame_mod.PageFrame,
        buddy: frame_mod.BuddyAllocator,

        fn allocFn(ctx: *anyopaque, order: u8) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const pa = self.buddy.allocPages(order) orelse return null;
            return self.mem_buf.ptr + @as(usize, @intCast(pa.value));
        }

        fn freeFn(ctx: *anyopaque, ptr: [*]u8, order: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const off = @intFromPtr(ptr) - @intFromPtr(self.mem_buf.ptr);
            self.buddy.freePages(PhysAddr.fromInt(off), order);
        }
    };

    const arena_pages: usize = 1024;
    const raw_buf = try testing.allocator.alignedAlloc(u8, .fromByteUnits(page_size), arena_pages * page_size);
    defer testing.allocator.free(raw_buf);
    const frames = try testing.allocator.alloc(frame_mod.PageFrame, arena_pages);
    defer testing.allocator.free(frames);

    var sim = SimArena{
        .mem_buf = raw_buf,
        .frames = frames,
        .buddy = frame_mod.BuddyAllocator.init(frames, 0),
    };
    sim.buddy.addUsableRange(0, arena_pages);

    var slab = SlabAllocator.init(.{
        .ctx = @ptrCast(&sim),
        .allocPages = SimArena.allocFn,
        .freePages = SimArena.freeFn,
    });
    const gpa = slab.allocator();

    // Exercise Zig's unmanaged ArrayList growing across slab classes and into Buddy multi-page allocations.
    var list: std.ArrayList(u64) = .empty;
    defer list.deinit(gpa);
    for (0..2000) |i| {
        try list.append(gpa, i * 3 + 7);
    }
    for (list.items, 0..) |val, i| {
        try testing.expectEqual(i * 3 + 7, val);
    }

    // Exercise every slab size class with distinct poison patterns.
    var slices: [size_classes.len][]u8 = undefined;
    for (size_classes, 0..) |sz, idx| {
        slices[idx] = try gpa.alloc(u8, sz);
        @memset(slices[idx], @intCast(idx + 1));
    }
    for (slices, 0..) |s, idx| {
        try testing.expectEqual(@as(u8, @intCast(idx + 1)), s[0]);
        try testing.expectEqual(@as(u8, @intCast(idx + 1)), s[s.len - 1]);
        gpa.free(s);
    }
}
