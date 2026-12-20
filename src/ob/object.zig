//! Unified reference-counted kernel object header (`ObjectHeader`).
//!
//! Every kernel-managed resource (`Thread`, `VmObject`, `VmAddressRegion`,
//! `Channel`, future `Process`/`Port`/`FileObject`) embeds `ObjectHeader` so
//! `HandleTable` and `Channel` IPC manage all kernel capabilities uniformly
//! with atomic lifetime tracking and runtime type safety.

const std = @import("std");

/// Magic cookie validating intact `ObjectHeader` instances (`0xCA7E_50B1`).
pub const object_magic: u32 = 0xCA7E_50B1;

/// Runtime type discriminator for kernel objects.
pub const ObjectType = enum(u16) {
    thread = 1,
    vm_object = 2,
    vm_address_region = 3,
    channel = 4,
    port = 5,
    device = 6,
    process = 7,
    file = 8,
    tcp_stream = 9,
};

/// Polymorphic lifecycle VTable attached to every `ObjectHeader`.
pub const ObjectVTable = struct {
    /// Invoked once when `ref_count` drops from 1 to 0.
    destroy: *const fn (header: *ObjectHeader) void,
};

var next_koid: std.atomic.Value(u64) = .init(1);

/// Intrusive header embedded in every reference-counted Cater kernel object.
pub const ObjectHeader = struct {
    magic: u32 = object_magic,
    obj_type: ObjectType,
    ref_count: std.atomic.Value(u32) = .init(1),
    /// Globally unique Kernel Object ID assigned at creation.
    koid: u64,
    vtable: *const ObjectVTable,

    /// Initializes a new `ObjectHeader` with `ref_count = 1` and a unique `koid`.
    pub fn init(obj_type: ObjectType, vtable: *const ObjectVTable) ObjectHeader {
        return .{
            .magic = object_magic,
            .obj_type = obj_type,
            .ref_count = .init(1),
            .koid = next_koid.fetchAdd(1, .monotonic),
            .vtable = vtable,
        };
    }

    /// Returns true if the header magic matches `object_magic`.
    pub inline fn isValid(self: *const ObjectHeader) bool {
        return self.magic == object_magic;
    }

    /// Increments the atomic reference count (requires current count >= 1).
    pub fn retain(self: *ObjectHeader) void {
        std.debug.assert(self.isValid());
        const prev = self.ref_count.fetchAdd(1, .monotonic);
        std.debug.assert(prev >= 1);
    }

    /// Promote a weak reference while an external lifetime lock prevents
    /// storage reclamation. Never read the poisoned magic during final release
    /// and never resurrect an object whose last owner has already left.
    pub fn tryRetain(self: *ObjectHeader) bool {
        var current = self.ref_count.load(.monotonic);
        while (current != 0 and current != std.math.maxInt(u32)) {
            current = self.ref_count.cmpxchgWeak(current, current + 1, .acquire, .monotonic) orelse return true;
        }
        return false;
    }

    /// Decrements the atomic reference count and invokes `vtable.destroy` when reaching zero.
    pub fn release(self: *ObjectHeader) void {
        std.debug.assert(self.isValid());
        const prev = self.ref_count.fetchSub(1, .acq_rel);
        std.debug.assert(prev >= 1);
        if (prev == 1) {
            self.magic = 0; // Poison header immediately before destruction to catch UAF
            self.vtable.destroy(self);
        }
    }

    /// Returns the current reference count snapshot (for diagnostics and tests).
    pub fn refCount(self: *const ObjectHeader) u32 {
        return self.ref_count.load(.acquire);
    }

    /// Safely downcasts `self` to its enclosing concrete object type `T` after verifying `expected_type`.
    pub fn downcast(self: *ObjectHeader, comptime T: type, expected_type: ObjectType) ?*T {
        if (!self.isValid() or self.obj_type != expected_type) return null;
        return @fieldParentPtr("header", self);
    }
};

test "a weak reference cannot resurrect an object during final release" {
    const Fixture = struct {
        fn destroy(_: *ObjectHeader) void {}
    };
    var header = ObjectHeader.init(.file, &.{ .destroy = Fixture.destroy });
    try std.testing.expect(header.tryRetain());
    header.release();
    try std.testing.expectEqual(1, header.refCount());
    header.release();
    try std.testing.expect(!header.tryRetain());
    try std.testing.expectEqual(0, header.refCount());
}
