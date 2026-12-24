//! Generation-tagged capability `HandleTable` mapping handles to kernel objects.
//!
//! Protects against stale-handle ABA reuse bugs by embedding an 11-bit
//! generation counter in every 32-bit `Handle`. Fully thread-safe and
//! host-unit-testable via `kernel/host_tests.zig`.

const std = @import("std");
const mem = std.mem;
const object = @import("object.zig");
const rights_mod = @import("rights.zig");

/// Reference count and identity shared by kernel objects.
pub const ObjectHeader = object.ObjectHeader;
/// Kind checked during typed handle lookup.
pub const ObjectType = object.ObjectType;
/// Operations allowed through an individual handle.
pub const Rights = rights_mod.Rights;

/// 32-bit opaque capability handle carrying slot index and ABA generation tag.
pub const Handle = packed struct(u32) {
    index: u20 = 0,
    generation: u11 = 0,
    valid: u1 = 0,

    /// Canonical invalid handle sentinel (`0`).
    pub const invalid: Handle = .{ .index = 0, .generation = 0, .valid = 0 };

    /// Returns true if this handle has its validity bit set.
    pub inline fn isValid(self: Handle) bool {
        return self.valid != 0;
    }

    /// Converts the handle to a raw 32-bit integer for syscall/logging representation.
    pub inline fn toU32(self: Handle) u32 {
        return @bitCast(self);
    }

    /// Decodes a raw 32-bit integer back into a typed `Handle`.
    pub inline fn fromU32(raw: u32) Handle {
        return @bitCast(raw);
    }
};

/// Ownership-transferred capability tuple carried in-flight inside an IPC `ChannelMessage`.
pub const TransferredCapability = struct {
    obj: *ObjectHeader,
    rights: Rights,
};

/// Errors returned by `HandleTable` operations.
pub const HandleError = error{
    InvalidHandle,
    WrongObjectType,
    AccessDenied,
    TableFull,
    OutOfMemory,
};

const HandleSlot = struct {
    obj: ?*ObjectHeader = null,
    rights: Rights = Rights.none,
    generation: u11 = 1,
};

/// Per-process / per-domain capability table mapping `Handle`s to `(*ObjectHeader, Rights)`.
pub const HandleTable = struct {
    allocator: mem.Allocator,
    slots: std.ArrayList(HandleSlot) = .empty,
    lock: std.atomic.Value(bool) = .init(false),
    irq_save: ?*const fn () usize = null,
    irq_restore: ?*const fn (usize) void = null,
    live_count: usize = 0,

    /// Initializes an empty `HandleTable` backed by `allocator`.
    pub fn init(allocator: mem.Allocator) HandleTable {
        return .{ .allocator = allocator };
    }

    /// Optional IRQ-save hooks for kernel SMP interrupt safety (omitted in host unit tests).
    pub fn setIrqHooks(self: *HandleTable, save_fn: *const fn () usize, restore_fn: *const fn (usize) void) void {
        self.irq_save = save_fn;
        self.irq_restore = restore_fn;
    }

    /// Releases every remaining live object reference and frees the backing slot table.
    pub fn deinit(self: *HandleTable) void {
        for (self.slots.items) |*slot| {
            if (slot.obj) |obj| {
                slot.obj = null;
                slot.generation +%= 1;
                if (slot.generation == 0) slot.generation = 1;
                self.live_count -|= 1;
                obj.release();
            }
        }
        self.slots.deinit(self.allocator);
        self.slots = .empty;
    }

    /// Inserts `obj` with `rights`, incrementing `obj`'s reference count (+1).
    pub fn insertRetained(self: *HandleTable, obj: *ObjectHeader, rights: Rights) HandleError!Handle {
        obj.retain();
        errdefer obj.release();
        return self.adopt(obj, rights);
    }

    /// Adopts an existing +1 reference to `obj` into a free handle slot without extra retain.
    pub fn adopt(self: *HandleTable, obj: *ObjectHeader, rights: Rights) HandleError!Handle {
        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        for (self.slots.items, 0..) |*slot, idx| {
            if (slot.obj == null) {
                slot.obj = obj;
                slot.rights = rights;
                self.live_count += 1;
                return .{
                    .index = @intCast(idx),
                    .generation = slot.generation,
                    .valid = 1,
                };
            }
        }

        if (self.slots.items.len >= (@as(usize, 1) << 20)) return error.TableFull;
        const idx = self.slots.items.len;
        try self.slots.append(self.allocator, .{
            .obj = obj,
            .rights = rights,
            .generation = 1,
        });
        self.live_count += 1;
        return .{
            .index = @intCast(idx),
            .generation = 1,
            .valid = 1,
        };
    }

    /// Validates `handle`, checks optional `expected_type` and `required_rights`, and returns a **retained** `*ObjectHeader`.
    ///
    /// Caller MUST call `obj.release()` when finished so concurrent handle closes cannot cause UAF.
    pub fn lookupRetained(
        self: *HandleTable,
        handle: Handle,
        expected_type: ?ObjectType,
        required_rights: Rights,
    ) HandleError!*ObjectHeader {
        if (!handle.isValid()) return error.InvalidHandle;

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        const idx: usize = handle.index;
        if (idx >= self.slots.items.len) return error.InvalidHandle;
        const slot = &self.slots.items[idx];
        const obj = slot.obj orelse return error.InvalidHandle;
        if (slot.generation != handle.generation) return error.InvalidHandle;
        if (expected_type) |exp| {
            if (obj.obj_type != exp) return error.WrongObjectType;
        }
        if (!slot.rights.contains(required_rights)) return error.AccessDenied;

        obj.retain();
        return obj;
    }

    /// Duplicates `handle` with monotonically attenuated rights (`source.rights.intersect(rights_mask)`).
    ///
    /// Requires `Rights.duplicate` on `handle`.
    pub fn duplicate(self: *HandleTable, handle: Handle, rights_mask: Rights) HandleError!Handle {
        if (!handle.isValid()) return error.InvalidHandle;

        var obj_to_dup: *ObjectHeader = undefined;
        var attenuated: Rights = undefined;

        {
            const saved = self.acquireLock();
            defer self.releaseLock(saved);

            const idx: usize = handle.index;
            if (idx >= self.slots.items.len) return error.InvalidHandle;
            const slot = &self.slots.items[idx];
            const obj = slot.obj orelse return error.InvalidHandle;
            if (slot.generation != handle.generation) return error.InvalidHandle;
            if (!slot.rights.contains(.{ .duplicate = true })) return error.AccessDenied;

            attenuated = slot.rights.intersect(rights_mask);
            obj.retain();
            obj_to_dup = obj;
        }

        errdefer obj_to_dup.release();
        return self.adopt(obj_to_dup, attenuated);
    }

    /// Atomically removes `handle` from this table and returns its +1 capability for IPC transfer.
    ///
    /// Requires `Rights.transfer` on `handle`.
    pub fn takeForTransfer(self: *HandleTable, handle: Handle) HandleError!TransferredCapability {
        if (!handle.isValid()) return error.InvalidHandle;

        const saved = self.acquireLock();
        defer self.releaseLock(saved);

        const idx: usize = handle.index;
        if (idx >= self.slots.items.len) return error.InvalidHandle;
        const slot = &self.slots.items[idx];
        const obj = slot.obj orelse return error.InvalidHandle;
        if (slot.generation != handle.generation) return error.InvalidHandle;
        if (!slot.rights.contains(.{ .transfer = true })) return error.AccessDenied;

        const cap = TransferredCapability{
            .obj = obj,
            .rights = slot.rights,
        };
        slot.obj = null;
        slot.rights = Rights.none;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        self.live_count -= 1;
        return cap;
    }

    /// Closes `handle`, increments its slot generation (preventing ABA), and releases its object reference.
    pub fn close(self: *HandleTable, handle: Handle) HandleError!void {
        if (!handle.isValid()) return error.InvalidHandle;

        var obj_to_release: *ObjectHeader = undefined;
        {
            const saved = self.acquireLock();
            defer self.releaseLock(saved);

            const idx: usize = handle.index;
            if (idx >= self.slots.items.len) return error.InvalidHandle;
            const slot = &self.slots.items[idx];
            const obj = slot.obj orelse return error.InvalidHandle;
            if (slot.generation != handle.generation) return error.InvalidHandle;

            obj_to_release = obj;
            slot.obj = null;
            slot.rights = Rights.none;
            slot.generation +%= 1;
            if (slot.generation == 0) slot.generation = 1;
            self.live_count -= 1;
        }

        // Release outside the HandleTable lock so object destructors can safely touch locks/allocators.
        obj_to_release.release();
    }

    /// Returns the number of currently active handles in this table.
    pub fn count(self: *const HandleTable) usize {
        return self.live_count;
    }

    /// Clones all live handle slots (preserving exact handle IDs, generations, and rights) from `src` for `fork`.
    pub fn cloneFrom(self: *HandleTable, src: *HandleTable) HandleError!void {
        const saved = src.acquireLock();
        defer src.releaseLock(saved);

        try self.slots.ensureTotalCapacity(self.allocator, src.slots.items.len);
        for (src.slots.items) |slot| {
            if (slot.obj) |obj| {
                obj.retain();
                self.live_count += 1;
            }
            self.slots.appendAssumeCapacity(slot);
        }
    }

    fn acquireLock(self: *HandleTable) usize {
        const saved = if (self.irq_save) |f| f() else 0;
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        return saved;
    }

    fn releaseLock(self: *HandleTable, saved_irq: usize) void {
        self.lock.store(false, .release);
        if (self.irq_restore) |f| f(saved_irq);
    }
};

test "HandleTable enforces ABA generation protection, monotonic rights attenuation, transfer, and destruction" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const DummyObj = struct {
        header: ObjectHeader,
        destroyed_flag: *bool,

        const vtable = object.ObjectVTable{
            .destroy = destroyFn,
        };

        fn destroyFn(hdr: *ObjectHeader) void {
            const self: *@This() = @fieldParentPtr("header", hdr);
            self.destroyed_flag.* = true;
        }
    };

    var destroyed_a = false;
    var obj_a = DummyObj{
        .header = ObjectHeader.init(.vm_object, &DummyObj.vtable),
        .destroyed_flag = &destroyed_a,
    };

    var table = HandleTable.init(alloc);
    defer table.deinit();

    // Adopt initial +1 reference with default VMO rights.
    const h1 = try table.adopt(&obj_a.header, Rights.default_vmo);
    try testing.expectEqual(@as(usize, 1), table.count());

    // Duplicate with monotonic attenuation to read-only + transfer (dropping write & duplicate).
    const h_ro = try table.duplicate(h1, Rights.read_only.unionWith(.{ .transfer = true }));
    try testing.expectEqual(@as(u32, 2), obj_a.header.refCount());

    // Read lookup succeeds; write lookup and further duplication must fail with AccessDenied.
    const looked = try table.lookupRetained(h_ro, .vm_object, Rights.read_only);
    looked.release();
    try testing.expectError(error.AccessDenied, table.lookupRetained(h_ro, .vm_object, .{ .write = true }));
    try testing.expectError(error.WrongObjectType, table.lookupRetained(h_ro, .channel, Rights.read_only));
    try testing.expectError(error.AccessDenied, table.duplicate(h_ro, Rights.all));

    // Close h1; slot 0 is freed and its generation increments.
    try table.close(h1);
    try testing.expect(!destroyed_a);
    try testing.expectError(error.InvalidHandle, table.lookupRetained(h1, null, Rights.none));

    // Reuse slot 0 with a second object -> old `h1` must STILL fail lookup (ABA protection!).
    var destroyed_b = false;
    var obj_b = DummyObj{
        .header = ObjectHeader.init(.channel, &DummyObj.vtable),
        .destroyed_flag = &destroyed_b,
    };
    const h_reused = try table.adopt(&obj_b.header, Rights.default_channel);
    try testing.expectEqual(h1.index, h_reused.index);
    try testing.expect(h1.generation != h_reused.generation);
    try testing.expectError(error.InvalidHandle, table.lookupRetained(h1, null, Rights.none));

    // Take `h_ro` for IPC transfer and release it -> triggers `obj_a` destruction!
    const transferred = try table.takeForTransfer(h_ro);
    try testing.expectError(error.InvalidHandle, table.lookupRetained(h_ro, null, Rights.none));
    try testing.expect(!destroyed_a);
    transferred.obj.release();
    try testing.expect(destroyed_a);

    try table.close(h_reused);
    try testing.expect(destroyed_b);
    try testing.expectEqual(@as(usize, 0), table.count());
}
