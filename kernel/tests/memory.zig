//! Kernel integration tests for memory. The test thread owns the fixtures.
//! Workers publish completion before the next suite can reuse resources.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const log = @import("../core/diagnostics/log.zig");
const mm_frame = @import("../memory/frame.zig");
const mm_slab = @import("../memory/slab.zig");
const mm_vmo = @import("../memory/vmo.zig");
const mm_kernel = @import("../memory/kernel_space.zig");
const mm_as = @import("../memory/address_space.zig");
const mm_usercopy = @import("../memory/usercopy.zig");

/// Exercise physical allocation and address reservations.
pub fn testMemoryAndVmar() void {
    const gpa = mm_slab.allocator();
    const vmo = mm_vmo.VmObject.createAnonymous(gpa, 3 * mm_frame.page_size) catch @panic("ktest[2]: VMO alloc failed");
    const mapped_va = mm_kernel.kernelVmar().mapVmo(vmo, hal.mmu_types.PageFlags.kernel_rw, mm_frame.page_size) catch
        @panic("ktest[2]: VMAR map failed");

    const pattern = "Cater W^X VMO/VMAR Coherence Check";
    const slice = mapped_va.toManyPtr(u8)[0 .. 3 * mm_frame.page_size];
    @memcpy(slice[0..pattern.len], pattern);
    slice[2 * mm_frame.page_size + 77] = 0x5A;

    var readback: [pattern.len]u8 = undefined;
    vmo.readBytes(0, &readback) catch @panic("ktest[2]: VMO readBytes failed");
    if (!std.mem.eql(u8, &readback, pattern)) @panic("ktest[2]: VMO/VMAR coherence mismatch");
    if (mm_kernel.rootPageTable().translate(mapped_va) == null) @panic("ktest[2]: MMU translate returned null");

    mm_kernel.kernelVmar().unmap(mapped_va, mm_frame.page_size) catch @panic("ktest[2]: VMAR unmap failed");
    vmo.release();
    if (mm_kernel.rootPageTable().translate(mapped_va) != null) @panic("ktest[2]: unmapped VA still present");

    log.info(.ktest, "[PASS 2/8] Buddy PMM, Slab heap, VMO/VMAR Treap mapping & page unmap", .{});
}

fn refuseTablePage() ?mm_as.PhysAddr {
    return null;
}

// Neither root has been published to a task. Inject failure after VMA
// capacity has been reserved and check the original CoW leaves in place.
noinline fn testMappingRollback(space: *mm_as.AddressSpace, base: u64) void {
    const page = mm_frame.page_size;
    const before = space.memory();
    if (before.usage.mapped != 3 * page or before.usage.data != 2 * page or before.resident != 3 * page)
        @panic("ktest[5]: fork mapping totals");
    space.pt_root.prepare4k(mm_as.VirtAddr.fromInt(base), refuseTablePage) catch @panic("ktest[5]: prepared branch allocated again");
    if (space.pt_root.prepare4k(mm_as.VirtAddr.fromInt(mm_as.user_mmap_base), refuseTablePage)) |_| {
        @panic("ktest[5]: expected missing branch");
    } else |err| if (err != error.OutOfMemory) @panic("ktest[5]: branch allocation error");

    const saved = space.allocator;
    space.vmas.ensureUnusedCapacity(saved, 2) catch @panic("ktest[5]: reserve VMA split");
    space.allocator = .failing;
    defer space.allocator = saved;
    if (space.mapAnonymous(page, .{
        .access = .{ .read = true, .write = true, .execute = false },
        .budget = .{},
        .placement = .{ .replace = base },
    })) |_| {
        @panic("ktest[5]: staged mapping unexpectedly succeeded");
    } else |err| if (err != error.OutOfMemory) @panic("ktest[5]: staging error");
    if (!std.meta.eql(space.memory(), before)) @panic("ktest[5]: failed replacement changed totals");
}

/// Check copy-on-write isolation and user copy failures.
pub fn testUserAddressSpaceCowAndUsercopy() void {
    const gpa = mm_slab.allocator();
    const before_free = mm_frame.globalStats().free_frames;

    const parent_as = mm_as.AddressSpace.create(gpa) catch @panic("ktest[5]: AddressSpace.create failed");
    const rw_va: u64 = 0x0000_0000_0040_0000;
    const ro_va: u64 = 0x0000_0000_0050_0000;
    parent_as.mapSegmentZeroed(rw_va, 2 * mm_frame.page_size, .{ .read = true, .write = true, .execute = false }, false, .{}) catch
        @panic("ktest[5]: mapSegmentZeroed rw failed");
    parent_as.mapSegmentZeroed(ro_va, mm_frame.page_size, .{ .read = true, .write = false, .execute = false }, false, .{}) catch
        @panic("ktest[5]: mapSegmentZeroed ro failed");

    // 1. Cross-page HHDM usercopy write + read round-trip.
    const payload = "Cater-SUM0-CrossPage-Copy-Verification-Payload-2026";
    const cross_va = rw_va + mm_frame.page_size - 11;
    mm_usercopy.copyToUser(parent_as, cross_va, payload) catch @panic("ktest[5]: copyToUser failed");
    var read_buf: [payload.len]u8 = undefined;
    mm_usercopy.copyFromUser(parent_as, &read_buf, cross_va) catch @panic("ktest[5]: copyFromUser failed");
    if (!std.mem.eql(u8, &read_buf, payload)) @panic("ktest[5]: usercopy round-trip mismatch");

    // 2. Reject kernel-half, NULL, and read-only user writes cleanly with BadUserPointer.
    if (mm_usercopy.copyFromUser(parent_as, &read_buf, 0xFFFF_FFFF_8000_0000)) |_| {
        @panic("ktest[5]: kernel-half pointer was not rejected");
    } else |err| {
        if (err != error.BadUserPointer) @panic("ktest[5]: wrong error for kernel-half pointer");
    }
    if (mm_usercopy.copyToUser(parent_as, ro_va, "deny")) |_| {
        @panic("ktest[5]: write to read-only user page was not rejected");
    } else |err| {
        if (err != error.BadUserPointer) @panic("ktest[5]: wrong error for RO user write");
    }

    // 3. CoW clone: parent & child initially share physical frames with ref_count == 2.
    const child_as = parent_as.cloneCow() catch @panic("ktest[5]: cloneCow failed");
    testMappingRollback(child_as, rw_va);
    const parent_leaf_before = parent_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: parent leaf missing");
    const child_leaf_before = child_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: child leaf missing");
    if (parent_leaf_before.phys.value != child_leaf_before.phys.value) {
        @panic("ktest[5]: CoW clone did not share physical frame");
    }
    if (!parent_leaf_before.flags.cow or parent_leaf_before.flags.writable) {
        @panic("ktest[5]: parent PTE not marked read-only CoW");
    }
    if (mm_frame.refCount(parent_leaf_before.phys) != 2) {
        @panic("ktest[5]: shared CoW frame ref_count != 2");
    }

    // 4. Child write through usercopy breaks CoW cleanly without mutating parent.
    const child_msg = "CHILD-MUTATED-COW-PAGE";
    mm_usercopy.copyToUser(child_as, cross_va, child_msg) catch @panic("ktest[5]: child CoW copyToUser failed");
    var parent_check: [payload.len]u8 = undefined;
    mm_usercopy.copyFromUser(parent_as, &parent_check, cross_va) catch @panic("ktest[5]: parent post-CoW read failed");
    if (!std.mem.eql(u8, &parent_check, payload)) @panic("ktest[5]: child CoW write corrupted parent memory");

    var child_check: [child_msg.len]u8 = undefined;
    mm_usercopy.copyFromUser(child_as, &child_check, cross_va) catch @panic("ktest[5]: child post-CoW read failed");
    if (!std.mem.eql(u8, &child_check, child_msg)) @panic("ktest[5]: child post-CoW mismatch");

    // 5. Parent write fault promotes remaining sole-owned page in-place (ref_count == 1 -> RW).
    if (!parent_as.handlePageFault(rw_va, true)) @panic("ktest[5]: parent CoW promotion failed");
    const parent_leaf_after = parent_as.pt_root.queryLeaf4k(mm_as.VirtAddr.fromInt(rw_va)) orelse
        @panic("ktest[5]: parent promoted leaf missing");
    if (!parent_leaf_after.flags.writable or parent_leaf_after.flags.cow) {
        @panic("ktest[5]: parent PTE not promoted to writable");
    }

    child_as.destroy();
    parent_as.destroy();

    const after_free = mm_frame.globalStats().free_frames;
    if (after_free != before_free) {
        log.err(.ktest, "ktest[5]: frame leak detected (before={d}, after={d})", .{ before_free, after_free });
        @panic("ktest[5]: AddressSpace destroy leaked physical frames");
    }

    log.info(.ktest, "[PASS 5/8] Per-process CoW AddressSpace, HHDM usercopy & zero-leak teardown (free={d})", .{
        after_free,
    });
}
