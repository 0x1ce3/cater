//! Virtual Memory Object (`VmObject` / VMO) abstraction.
//!
//! Represents an architecture-independent contiguous sequence of virtual memory
//! pages backed either by anonymous physical frames (with `PageFrame` atomic
//! reference counting) or a fixed physical/MMIO range. Decoupled from hardware
//! page tables so the same VMO can be mapped into one or more `VmAddressRegion`s.

const std = @import("std");
const mem = std.mem;
const addr = @import("addr.zig");
const frame = @import("frame.zig");
const align_util = @import("../lib/align.zig");
const ob = @import("../objects/object.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;

/// Backing storage policy for a `VmObject`.
pub const VmoBacking = union(enum) {
    /// Dynamically allocated order-0 physical frames tracked via `PageFrame.ref_count`.
    anonymous: []PhysAddr,
    /// Contiguous unowned physical address range (MMIO peripherals or DMA buffers).
    physical: PhysAddr,
};

/// Reference-counted virtual memory object (`ob.ObjectType.vm_object`).
pub const VmObject = struct {
    /// Unified intrusive kernel object header for `HandleTable` and `Channel` transfer.
    header: ob.ObjectHeader,
    allocator: mem.Allocator,
    size_bytes: usize,
    page_count: usize,
    backing: VmoBacking,

    const object_vtable = ob.ObjectVTable{
        .destroy = destroyFromHeader,
    };

    /// Creates an anonymous zero-filled `VmObject` backed by `bytesToPages(size_bytes)` physical frames.
    pub fn createAnonymous(allocator: mem.Allocator, size_bytes: usize) error{ OutOfMemory, InvalidSize }!*VmObject {
        if (size_bytes == 0) return error.InvalidSize;
        const pages = align_util.bytesToPages(size_bytes);

        const vmo = try allocator.create(VmObject);
        errdefer allocator.destroy(vmo);

        const phys_list = try allocator.alloc(PhysAddr, pages);
        errdefer allocator.free(phys_list);

        var allocated: usize = 0;
        errdefer {
            for (0..allocated) |i| {
                _ = frame.decRef(phys_list[i]);
            }
        }

        for (0..pages) |i| {
            const pa = frame.allocZeroedPage() orelse return error.OutOfMemory;
            phys_list[i] = pa;
            allocated += 1;
        }

        vmo.* = .{
            .header = ob.ObjectHeader.init(.vm_object, &object_vtable),
            .allocator = allocator,
            .size_bytes = pages * page_size,
            .page_count = pages,
            .backing = .{ .anonymous = phys_list },
        };
        return vmo;
    }

    /// Creates a physical/MMIO `VmObject` covering `[phys_base, phys_base + aligned_size)`.
    pub fn createPhysical(
        allocator: mem.Allocator,
        phys_base: PhysAddr,
        size_bytes: usize,
    ) error{ OutOfMemory, InvalidSize }!*VmObject {
        if (size_bytes == 0) return error.InvalidSize;
        const aligned_base = phys_base.alignDown(page_size);
        const offset_in_page = phys_base.value - aligned_base.value;
        const pages = align_util.bytesToPages(@as(usize, @intCast(offset_in_page)) + size_bytes);

        const vmo = try allocator.create(VmObject);
        vmo.* = .{
            .header = ob.ObjectHeader.init(.vm_object, &object_vtable),
            .allocator = allocator,
            .size_bytes = pages * page_size,
            .page_count = pages,
            .backing = .{ .physical = aligned_base },
        };
        return vmo;
    }

    /// Safely downcasts a generic `*ob.ObjectHeader` to `*VmObject`.
    pub fn fromHeader(hdr: *ob.ObjectHeader) ?*VmObject {
        return hdr.downcast(VmObject, .vm_object);
    }

    /// Increments the atomic reference count on this VMO.
    pub fn retain(self: *VmObject) void {
        self.header.retain();
    }

    /// Decrements the reference count and destroys the VMO (and its frames) when it reaches zero.
    pub fn release(self: *VmObject) void {
        self.header.release();
    }

    /// Returns the physical address of the `page_index`-th 4 KiB page inside this VMO.
    pub fn pagePhys(self: *const VmObject, page_index: usize) ?PhysAddr {
        if (page_index >= self.page_count) return null;
        return switch (self.backing) {
            .anonymous => |pages| pages[page_index],
            .physical => |base| base.add(@as(u64, page_index) * page_size),
        };
    }

    /// Copies bytes from `src` into this anonymous VMO at `offset` via HHDM.
    pub fn writeBytes(self: *const VmObject, offset: usize, src: []const u8) error{OutOfBounds}!void {
        if (offset + src.len > self.size_bytes) return error.OutOfBounds;
        var pos: usize = 0;
        while (pos < src.len) {
            const abs = offset + pos;
            const page_idx = abs >> addr.page_shift;
            const in_page = abs & (page_size - 1);
            const chunk = @min(page_size - in_page, src.len - pos);
            const pa = self.pagePhys(page_idx).?;
            const dst = pa.toManyPtr(u8) + in_page;
            @memcpy(dst[0..chunk], src[pos .. pos + chunk]);
            pos += chunk;
        }
    }

    /// Copies bytes out of this VMO at `offset` into `dst` via HHDM.
    pub fn readBytes(self: *const VmObject, offset: usize, dst: []u8) error{OutOfBounds}!void {
        if (offset + dst.len > self.size_bytes) return error.OutOfBounds;
        var pos: usize = 0;
        while (pos < dst.len) {
            const abs = offset + pos;
            const page_idx = abs >> addr.page_shift;
            const in_page = abs & (page_size - 1);
            const chunk = @min(page_size - in_page, dst.len - pos);
            const pa = self.pagePhys(page_idx).?;
            const src = pa.toManyPtr(u8) + in_page;
            @memcpy(dst[pos .. pos + chunk], src[0..chunk]);
            pos += chunk;
        }
    }

    fn destroyFromHeader(hdr: *ob.ObjectHeader) void {
        const self: *VmObject = @fieldParentPtr("header", hdr);
        self.destroy();
    }

    fn destroy(self: *VmObject) void {
        const alloc = self.allocator;
        switch (self.backing) {
            .anonymous => |pages| {
                for (pages) |pa| {
                    _ = frame.decRef(pa);
                }
                alloc.free(pages);
            },
            .physical => {},
        }
        alloc.destroy(self);
    }
};
