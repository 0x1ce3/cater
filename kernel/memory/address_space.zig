//! Per-process isolated U-mode virtual `AddressSpace` with Copy-on-Write (CoW).
//!
//! Layer 2 memory manager owning a private hardware root under shared kernel
//! mappings, tracked user VMA regions across
//! `[user_va_min, user_va_max)`, dynamic `brk` heap, `mmap`/`munmap` regions,
//! CoW `cloneCow()`, hardware page-fault resolution, and safe frame pinning for
//! HHDM `usercopy`.
//!
//! Concurrency invariant: protected by a Rank-2 `IrqSpinLock` (`.vmar`),
//! strictly obeying Cater's 7-rank lock hierarchy (`vmar < memory_alloc`).

const std = @import("std");
const mem = std.mem;
const addr = @import("addr.zig");
const frame = @import("frame.zig");
const footprint = @import("footprint.zig");
const Usage = footprint.Usage;
const vmo_mod = @import("vmo.zig");
const kernel_space = @import("kernel_space.zig");
const hal = @import("../hal/hal.zig");
const align_util = @import("../lib/align.zig");
const Mutex = @import("../core/sched/mutex.zig").Mutex;
const percpu = @import("../core/percpu.zig");
const spinlock = @import("../core/sync/spinlock.zig");

/// Address in the machine's physical address space.
pub const PhysAddr = addr.PhysAddr;
/// Address in a virtual mapping.
pub const VirtAddr = addr.VirtAddr;
/// Architecture-independent page permissions and attributes.
pub const PageFlags = hal.mmu_types.PageFlags;
/// Number of bytes in a base page.
pub const page_size = addr.page_size;

/// Lowest valid user virtual address (first 64 KiB permanently unmapped to catch NULL derefs).
pub const user_va_min: u64 = 0x0000_0000_0001_0000;
/// Exclusive upper bound of user virtual space (256 GiB, valid on both Sv39 and Sv48).
pub const user_va_max: u64 = 0x0000_0040_0000_0000;
/// Base address for dynamic `mmap` and `vmo_map` allocations.
pub const user_mmap_base: u64 = 0x0000_0010_0000_0000;
/// Top of the initial U-mode stack. Its lower boundary depends on the launch budget.
pub const user_stack_top: u64 = 0x0000_003F_FFF0_0000;
/// Per-operation ceilings supplied by the owner of the calling thread.
pub const Budget = footprint.Budget;

/// A retained page and the origin of this particular resolution. A hit in
/// a file cache and a copy-on-write fault both avoid storage I/O.
pub const LoadedPage = struct {
    phys: PhysAddr,
    from_storage: bool = false,
};

/// File-backed fault source. The provider owns the pages and mutex. The
/// mutex serializes page loads, reverse mappings, eviction and size changes.
/// A process retains its provider until every VMA has been detached.
pub const Pager = struct {
    const Alias = struct { space: *AddressSpace, va: u64, offset: u64 };

    mutex: *Mutex,
    allocator: mem.Allocator,
    load: *const fn (*Pager, u64) ?LoadedPage,
    aliases: std.ArrayList(Alias) = .empty,

    /// Release the registry after the last mapping has been detached.
    pub fn deinit(self: *Pager) void {
        std.debug.assert(self.aliases.items.len == 0);
        self.aliases.deinit(self.allocator);
    }

    /// Before reusing a cache frame, revoke its translations on every hart.
    /// The caller holds the provider mutex and keeps the frame alive.
    pub fn revoke(self: *Pager, offset: u64) void {
        var i: usize = 0;
        while (i < self.aliases.items.len) {
            if (self.aliases.items[i].offset == offset) {
                drop(self.aliases.swapRemove(i), true);
            } else i += 1;
        }
    }

    /// The caller serializes range changes and faults with mapping_mutex.
    pub fn detach(self: *Pager, space: *AddressSpace, start: u64, end: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var i: usize = 0;
        while (i < self.aliases.items.len) {
            const alias = self.aliases.items[i];
            if (alias.space == space and alias.va >= start and alias.va < end) {
                drop(self.aliases.swapRemove(i), false);
            } else i += 1;
        }
    }

    fn drop(alias: Alias, remote: bool) void {
        const va = VirtAddr.fromInt(alias.va);
        const space = alias.space;
        const guard = space.lock.lock();
        const pa = space.removePageLocked(va) catch unreachable;
        const shootdown = remote or space.shared_root;
        space.lock.unlock(guard);
        if (shootdown) hal.Mmu.flushShared(va, page_size);
        _ = frame.decRef(pa);
    }
};

/// Permissions for a user range. A writable page must also be readable.
pub const Protection = struct {
    read: bool,
    write: bool,
    execute: bool,

    fn validate(self: Protection) AddressSpaceError!void {
        if (self.write and (!self.read or self.execute)) return error.InvalidRange;
    }
};

/// The placement distinguishes a fresh ELF range from a replaceable
/// mmap target. The budget belongs to the caller, not the shared root.
pub const Mapping = struct {
    access: Protection,
    budget: Budget,
    placement: union(enum) { automatic, exclusive: u64, replace: u64 } = .automatic,
    shared: bool = false,
    stack: bool = false,
};

/// Mappings and translations sampled at the same instant under the VM lock.
pub const Memory = struct {
    usage: Usage,
    resident: u64,
    peak: u64,
};

/// Tracked contiguous virtual memory area inside a user `AddressSpace`.
pub const VmaRegion = struct {
    start: u64,
    end: u64,
    readable: bool,
    writable: bool,
    executable: bool,
    /// Shared mappings (e.g. `vmo_map` / `MAP_SHARED`) stay shared RW across `fork`.
    shared: bool = false,
    pager: ?*Pager = null,
    file_offset: u64 = 0,
    /// First page wholly beyond a private file snapshot. Retain the end
    /// address when splitting so the unbacked suffix still faults with SIGBUS.
    backed_end: u64 = user_va_max,
    heap: bool = false,
    stack: bool = false,

    fn charge(self: VmaRegion, bytes: u64) Usage {
        const kind: footprint.Kind = if (self.stack) .stack else if (self.writable and !self.shared) .data else .other;
        return Usage.range(bytes, kind);
    }

    fn overlap(self: VmaRegion, start: u64, end: u64) u64 {
        return @min(self.end, end) -| @max(self.start, start);
    }

    fn residentLimit(self: VmaRegion) u64 {
        return @min(self.end, self.backed_end);
    }

    fn setAccess(self: *VmaRegion, access: Protection) void {
        self.readable = access.read;
        self.writable = access.write;
        self.executable = access.execute;
    }

    /// Builds hardware `PageFlags` matching this VMA's permissions.
    pub fn toPageFlags(self: VmaRegion, cow: bool) PageFlags {
        // Keep the frame reachable for teardown and a future mprotect.
        // A permissionless hardware entry can be mistaken for a page table.
        const hidden = !self.readable and !self.writable and !self.executable;
        return .{
            .readable = self.readable or hidden,
            .writable = if (cow) false else self.writable,
            .executable = self.executable,
            .user = !hidden,
            .global = false,
            .cow = cow,
        };
    }
};

/// Errors returned by user `AddressSpace` operations.
pub const AddressSpaceError = error{
    OutOfMemory,
    InvalidRange,
    InvalidAlignment,
    AlreadyMapped,
    OutOfVirtualSpace,
    NotMapped,
    UnsupportedPageSize,
    InvalidAddress,
};

/// Isolated U-mode virtual address space owned by a single `Process`.
pub const AddressSpace = struct {
    allocator: mem.Allocator,
    pt_root: hal.Mmu.PageTableRoot,
    lock: spinlock.IrqSpinLock = spinlock.IrqSpinLock.init(.vmar),
    // Serialize provider lifetime and file range changes before taking a
    // provider mutex. Resident pages need only the VM lock above.
    mapping_mutex: Mutex = .{},
    shared_root: bool = false,
    vmas: std.ArrayList(VmaRegion) = .empty,
    brk_base: u64 = 0,
    brk_curr: u64 = 0,
    mmap_cursor: u64 = user_mmap_base,
    usage: Usage = .{},
    resident_pages: u64 = 0,
    peak_pages: std.atomic.Value(u64) = .init(0),

    /// Caller must hold a root reference but no process table lock.
    pub fn memory(self: *AddressSpace) Memory {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        return .{
            .usage = self.usage,
            .resident = self.resident_pages * page_size,
            .peak = self.peak_pages.load(.monotonic) * page_size,
        };
    }

    /// The lifecycle owner can sample the high-water mark without taking
    /// the lower-ranked VM lock. Only VM-locked mapping updates write it.
    pub fn peakResidentKiB(self: *const AddressSpace) u64 {
        return self.peak_pages.load(.monotonic) * (page_size / 1024);
    }

    fn installPageLocked(self: *AddressSpace, va: VirtAddr, pa: PhysAddr, flags: PageFlags) AddressSpaceError!void {
        try self.pt_root.map(va, pa, .size_4k, flags, frame.allocZeroedPage);
        self.resident_pages += 1;
        if (self.resident_pages > self.peak_pages.load(.monotonic))
            self.peak_pages.store(self.resident_pages, .monotonic);
    }

    fn removePageLocked(self: *AddressSpace, va: VirtAddr) AddressSpaceError!PhysAddr {
        const pa = try self.pt_root.unmap4k(va);
        std.debug.assert(self.resident_pages != 0);
        self.resident_pages -= 1;
        return pa;
    }

    /// Before publishing a sibling, require remote fences for this root
    /// until the last TCB has left it. No CPU residency snapshot is needed.
    pub fn shareRoot(self: *AddressSpace) void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        self.shared_root = true;
    }

    fn publishCode(self: *AddressSpace) void {
        if (self.shared_root) hal.Cpu.syncSharedInstructions() else hal.Cpu.syncInstructionCache();
    }

    /// Allocates a new isolated user `AddressSpace` sharing the kernel higher half.
    pub fn create(allocator: mem.Allocator) AddressSpaceError!*AddressSpace {
        const as = try allocator.create(AddressSpace);
        errdefer allocator.destroy(as);

        const pt_root = try hal.Mmu.createUserRoot(
            kernel_space.rootPageTable(),
            frame.allocZeroedPage,
        );

        as.* = .{
            .allocator = allocator,
            .pt_root = pt_root,
        };
        return as;
    }

    /// Unmaps all user pages, decrements physical frame refcounts, and frees lower-half page tables.
    pub fn destroy(self: *AddressSpace) void {
        const alloc = self.allocator;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            self.shared_root = false;

            for (self.vmas.items) |vma| {
                // File ranges detach only their resident translations before teardown.
                if (vma.pager == null) self.unmapPagesRangeLocked(vma.start, vma.residentLimit());
            }
            std.debug.assert(self.resident_pages == 0);
            self.vmas.deinit(alloc);
            hal.Mmu.destroyUserRoot(self.pt_root, frame.freeSinglePage);
        }
        alloc.destroy(self);
    }

    /// Install loadable segments, the signal trampoline or the initial
    /// stack. ELF overlap is an error, even for fully disjoint permissions.
    pub fn mapSegmentZeroed(self: *AddressSpace, start: u64, len: usize, access: Protection, stack: bool, budget: Budget) AddressSpaceError!void {
        if (!access.read and !access.execute) return error.InvalidRange;
        _ = try self.mapFrames(.zero, len, .{
            .placement = .{ .exclusive = start },
            .access = access,
            .stack = stack,
            .budget = budget,
        });
    }

    /// Writes initial image bytes directly into already-mapped user pages via HHDM.
    ///
    /// Bypasses user write protection so ELF `.text` and `.rodata` remain strictly
    /// read-only/executable in hardware PTEs while the kernel loads the image.
    pub fn writeInitialImageBytes(self: *AddressSpace, user_va: u64, data: []const u8) AddressSpaceError!void {
        if (data.len == 0) return;
        const end_va = std.math.add(u64, user_va, data.len) catch return error.InvalidRange;
        if (user_va < user_va_min or end_va > user_va_max) return error.InvalidRange;

        const guard = self.lock.lock();
        defer self.lock.unlock(guard);

        var written: usize = 0;
        while (written < data.len) {
            const cur_va = user_va + written;
            const page_va = align_util.alignDown(@intCast(cur_va), page_size);
            const page_off: usize = @intCast(cur_va - page_va);
            const chunk = @min(page_size - page_off, data.len - written);

            const leaf = self.pt_root.queryLeaf4k(VirtAddr.fromInt(page_va)) orelse return error.NotMapped;
            const dst = leaf.phys.toManyPtr(u8) + page_off;
            @memcpy(dst[0..chunk], data[written .. written + chunk]);
            written += chunk;
        }
    }

    /// Sets the initial program break base right above the highest ELF `PT_LOAD` segment.
    pub fn initBrk(self: *AddressSpace, base_va: u64) void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        const aligned = align_util.alignUp(@intCast(base_va), page_size);
        self.brk_base = aligned;
        self.brk_curr = aligned;
    }

    /// Adjusts the process heap break (`SYS_brk`), returning the resulting break address.
    pub fn sysBrk(self: *AddressSpace, requested_va: u64, budget: Budget) u64 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);

        if (requested_va == 0 or requested_va < self.brk_base or requested_va >= user_mmap_base) {
            return self.brk_curr;
        }

        const old_page_end = align_util.alignUp(@intCast(self.brk_curr), page_size);
        const new_page_end = align_util.alignUp(@intCast(requested_va), page_size);

        if (new_page_end > old_page_end) {
            // Reject expansion colliding with any existing non-heap VMA.
            if (self.overlapsAnyLocked(old_page_end, new_page_end)) {
                return self.brk_curr;
            }
            const next = budget.project(self.usage, .{}, Usage.range(new_page_end - old_page_end, .data)) catch return self.brk_curr;
            var va: u64 = old_page_end;
            while (va < new_page_end) : (va += page_size) {
                const pa = frame.allocZeroedPage() orelse {
                    self.unmapPagesRangeLocked(old_page_end, va);
                    return self.brk_curr;
                };
                self.installPageLocked(VirtAddr.fromInt(va), pa, PageFlags.user_rw) catch {
                    _ = frame.decRef(pa);
                    self.unmapPagesRangeLocked(old_page_end, va);
                    return self.brk_curr;
                };
            }
            self.extendBrkLocked(old_page_end, new_page_end) catch {
                self.unmapPagesRangeLocked(old_page_end, new_page_end);
                return self.brk_curr;
            };
            self.usage = next;
        } else if (new_page_end < old_page_end) {
            self.unmapRangeLocked(new_page_end, old_page_end) catch return self.brk_curr;
        }

        self.brk_curr = requested_va;
        return self.brk_curr;
    }

    /// Map zero-filled frames, optionally replacing an existing range.
    pub fn mapAnonymous(self: *AddressSpace, length: usize, request: Mapping) AddressSpaceError!u64 {
        return self.mapFrames(.zero, length, request);
    }

    /// A private snapshot can be shorter than the reserved address range.
    /// Only pages with file data are present. Remaining full pages are SIGBUS.
    pub fn mapSnapshot(self: *AddressSpace, snapshot: ?*const vmo_mod.VmObject, length: usize, request: Mapping) AddressSpaceError!u64 {
        return self.mapFrames(.{ .object = snapshot }, length, request);
    }

    /// Map a shared native VMO. A zero length requests the entire object.
    pub fn mapVmo(self: *AddressSpace, vmo: *const vmo_mod.VmObject, length: usize, access: Protection, budget: Budget) AddressSpaceError!u64 {
        if (length > vmo.size_bytes) return error.InvalidRange;
        return self.mapFrames(.{ .object = vmo }, if (length == 0) vmo.size_bytes else length, .{
            .access = access,
            .shared = true,
            .budget = budget,
        });
    }

    const Frames = union(enum) {
        zero,
        object: ?*const vmo_mod.VmObject,
    };

    const Plan = struct {
        region: VmaRegion,
        next: Usage,
        replacing: bool,
    };

    // A dry run must leave both address selection and VMA totals unchanged.
    fn planLocked(self: *const AddressSpace, length: usize, request: Mapping) AddressSpaceError!Plan {
        const access = request.access;
        try access.validate();
        if (length == 0 or length > user_va_max) return error.InvalidRange;
        const bytes = align_util.alignUp(length, page_size);
        var removed = Usage{};
        const base = switch (request.placement) {
            .automatic => self.findMmapGapLocked(bytes) orelse return error.OutOfVirtualSpace,
            .exclusive, .replace => |start| blk: {
                if (start % page_size != 0) return error.InvalidAlignment;
                if (start < user_va_min or start >= user_va_max or bytes > user_va_max - start) return error.InvalidRange;
                for (self.vmas.items) |vma| {
                    const count = vma.overlap(start, start + bytes);
                    if (count == 0) continue;
                    // Pager aliases need a sleepable detach by the owner.
                    if (request.placement == .exclusive or vma.pager != null) return error.AlreadyMapped;
                    removed = removed.plus(vma.charge(count));
                }
                break :blk start;
            },
        };
        const region = VmaRegion{
            .start = base,
            .end = base + bytes,
            .readable = access.read,
            .writable = access.write,
            .executable = access.execute,
            .shared = request.shared,
            .stack = request.stack,
        };
        const next = try request.budget.project(self.usage, removed, region.charge(bytes));
        const replacing = removed.mapped != 0;
        return .{ .region = region, .next = next, .replacing = replacing };
    }

    /// Reject an over-budget snapshot before copying file data. The VM
    /// lock is released for I/O, so mapFrames repeats this check at commit.
    pub fn checkSnapshot(self: *AddressSpace, length: usize, request: Mapping) AddressSpaceError!void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        _ = try self.planLocked(length, request);
    }

    fn mapFrames(self: *AddressSpace, frames: Frames, length: usize, request: Mapping) AddressSpaceError!u64 {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        const plan = try self.planLocked(length, request);
        var region = plan.region;
        const base = region.start;
        const bytes = region.end - base;
        const replacing = plan.replacing;
        const backed: usize = switch (frames) {
            .zero => bytes,
            .object => |maybe| if (maybe) |obj| @min(bytes, obj.size_bytes) else 0,
        };
        if (backed < bytes) region.backed_end = base + backed;
        try self.vmas.ensureUnusedCapacity(self.allocator, if (replacing) 2 else 1);

        // Stage the new frames and all missing page-table branches first.
        // If either allocation fails, the old leaves and VMAs are intact.
        const staged = if (replacing and frames == .zero)
            vmo_mod.VmObject.createAnonymous(self.allocator, bytes) catch return error.OutOfMemory
        else
            null;
        defer if (staged) |object| object.release();
        if (replacing) {
            var cursor = base;
            while (cursor < region.residentLimit()) : (cursor += page_size)
                try self.pt_root.prepare4k(VirtAddr.fromInt(cursor), frame.allocZeroedPage);
            try self.unmapRangeLocked(base, region.end);
        }

        const source = if (staged) |object| Frames{ .object = object } else frames;
        const flags = region.toPageFlags(false);
        var va = base;
        errdefer self.unmapPagesRangeLocked(base, va);
        while (va < region.residentLimit()) : (va += page_size) {
            const pa = switch (source) {
                .zero => frame.allocZeroedPage() orelse return error.OutOfMemory,
                .object => |obj| blk: {
                    const page = obj.?.pagePhys((va - base) / page_size) orelse unreachable;
                    frame.incRef(page);
                    break :blk page;
                },
            };
            errdefer _ = frame.decRef(pa);
            try self.installPageLocked(VirtAddr.fromInt(va), pa, flags);
        }
        self.vmas.appendAssumeCapacity(region);
        self.usage = plan.next;
        if (request.placement == .automatic) self.mmap_cursor = region.end;
        if (request.access.execute and request.placement != .exclusive) self.publishCode();
        return base;
    }

    /// Reserve a sparse shared view. No page tables or file bytes are
    /// allocated until the first CPU or usercopy access to each page.
    pub fn reserveFile(self: *AddressSpace, pager: *Pager, offset: u64, length: usize, writable: bool, budget: Budget) AddressSpaceError!u64 {
        const limit: u64 = 1 << 32;
        if (length == 0 or offset % page_size != 0 or offset >= limit or length > limit - offset) return error.InvalidRange;
        const bytes = mem.alignForward(usize, length, page_size);
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        const next = try budget.project(self.usage, .{}, Usage.range(bytes, .other));
        try self.vmas.ensureUnusedCapacity(self.allocator, 1);
        const base = self.findMmapGapLocked(bytes) orelse return error.OutOfVirtualSpace;
        self.vmas.appendAssumeCapacity(.{
            .start = base,
            .end = base + bytes,
            .readable = true,
            .writable = writable,
            .executable = false,
            .shared = true,
            .pager = pager,
            .file_offset = offset,
        });
        self.usage = next;
        self.mmap_cursor = base + bytes;
        return base;
    }

    /// Report per-process PTE residency without creating translations.
    pub fn residency(self: *AddressSpace, start: u64, result: []u8) AddressSpaceError!void {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        for (result, 0..) |*out, i| {
            const va = start + i * page_size;
            _ = self.findVmaLocked(va) orelse return error.NotMapped;
            out.* = @intFromBool(self.pt_root.queryLeaf4k(VirtAddr.fromInt(va)) != null);
        }
    }

    /// Verify coverage without pinning any frames or performing I/O.
    pub fn covers(self: *AddressSpace, start: u64, end: u64) bool {
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        var pos = start;
        while (pos < end) {
            const region = self.findVmaLocked(pos) orelse return false;
            pos = region.end;
        }
        return true;
    }

    /// Check the entire range and reserve both splits before changing any
    /// permissions. Shared mappings keep their original capability rights.
    pub fn protect(self: *AddressSpace, start: u64, end: u64, access: Protection, budget: Budget) (AddressSpaceError || error{AccessDenied})!void {
        try access.validate();
        if (start < user_va_min or start >= end or end > user_va_max or
            start % page_size != 0 or end % page_size != 0) return error.InvalidRange;
        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        var pos = start;
        var old = Usage{};
        var new = Usage{};
        while (pos < end) {
            var vma = self.findVmaLocked(pos) orelse return error.NotMapped;
            if (vma.shared or vma.pager != null) return error.AccessDenied;
            const bytes = @min(vma.end, end) - pos;
            old = old.plus(vma.charge(bytes));
            vma.setAccess(access);
            new = new.plus(vma.charge(bytes));
            pos = vma.end;
        }
        const next = try budget.project(self.usage, old, new);
        try self.vmas.ensureUnusedCapacity(self.allocator, 2);
        self.splitPrivateLocked(start);
        self.splitPrivateLocked(end);
        for (self.vmas.items) |*vma| {
            if (vma.start < start or vma.end > end) continue;
            vma.setAccess(access);
            var va = vma.start;
            while (va < vma.residentLimit()) : (va += page_size) {
                const virt = VirtAddr.fromInt(va);
                const leaf = self.pt_root.queryLeaf4k(virt) orelse continue;
                // A formerly read-only page may have become shared at fork.
                // Granting write must never make that frame mutable in place.
                const cow = access.write and frame.refCount(leaf.phys) > 1;
                self.pt_root.remap4k(virt, leaf.phys, vma.toPageFlags(cow)) catch unreachable;
            }
        }
        self.usage = next;
        if (self.shared_root) hal.Mmu.flushShared(VirtAddr.fromInt(start), end - start);
        if (access.execute) self.publishCode();
    }

    fn splitPrivateLocked(self: *AddressSpace, boundary: u64) void {
        for (self.vmas.items) |*region| {
            if (boundary <= region.start or boundary >= region.end) continue;
            var right = region.*;
            right.start = boundary;
            region.end = boundary;
            self.vmas.appendAssumeCapacity(right);
            return;
        }
    }

    /// Unmaps `[start_va, start_va + length)` (`SYS_munmap`), releasing frame refcounts and updating VMAs.
    pub fn unmapRange(self: *AddressSpace, start_va: u64, length: usize) AddressSpaceError!void {
        if (length == 0 or length > user_va_max) return error.InvalidRange;
        if (!align_util.isAligned(@intCast(start_va), page_size)) return error.InvalidAlignment;
        const aligned_len = align_util.alignUp(length, page_size);
        const end_va = std.math.add(u64, start_va, aligned_len) catch return error.InvalidRange;
        if (start_va < user_va_min or end_va > user_va_max) return error.InvalidRange;

        const guard = self.lock.lock();
        defer self.lock.unlock(guard);
        try self.unmapRangeLocked(start_va, end_va);
        // Reuse released stacks and their intermediate page tables. Without
        // this rewind, join loops consume a new virtual range on each launch.
        if (start_va >= user_mmap_base) self.mmap_cursor = @min(self.mmap_cursor, start_va);
    }

    /// Clones this `AddressSpace` using Copy-on-Write (`PageFrame.ref_count`) for `fork`/`clone`.
    pub fn cloneCow(self: *AddressSpace) AddressSpaceError!*AddressSpace {
        const child = try AddressSpace.create(self.allocator);
        errdefer child.destroy();

        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);

            // A sibling may still have a writable TLB entry. Revoke it
            // before any CoW fault, including after a partial clone failure.
            defer if (self.shared_root) hal.Mmu.flushShared(VirtAddr.fromInt(0), user_va_max);
            child.usage = self.usage;
            child.brk_base = self.brk_base;
            child.brk_curr = self.brk_curr;
            child.mmap_cursor = self.mmap_cursor;

            for (self.vmas.items) |vma| {
                try child.vmas.append(child.allocator, vma);
                // A child acquires its own reverse mappings on first touch.
                if (vma.pager != null) continue;
                var va = vma.start;
                while (va < vma.residentLimit()) : (va += page_size) {
                    const leaf = self.pt_root.queryLeaf4k(VirtAddr.fromInt(va)) orelse continue;
                    const needs_cow = vma.writable and !vma.shared;

                    var child_flags = leaf.flags;
                    if (needs_cow) {
                        child_flags.writable = false;
                        child_flags.cow = true;
                        // Demote parent writable PTE to read-only + CoW marker in place.
                        if (leaf.flags.writable or !leaf.flags.cow) {
                            try self.pt_root.remap4k(VirtAddr.fromInt(va), leaf.phys, child_flags);
                        }
                    }

                    frame.incRef(leaf.phys);
                    errdefer _ = frame.decRef(leaf.phys);
                    try child.installPageLocked(VirtAddr.fromInt(va), leaf.phys, child_flags);
                }
            }
        }

        // Flush local TLB outside the lock so parent immediately sees CoW read-only PTEs.
        hal.Mmu.flushLocalAll();
        return child;
    }

    /// Kernel integration checks use the same path as user data faults.
    pub fn handlePageFault(self: *AddressSpace, fault_va: u64, is_write: bool) bool {
        self.fault(fault_va, is_write, false) catch return false;
        return true;
    }

    const FaultError = error{ InvalidAccess, BusError };

    /// A missing file page gives SIGBUS. Permission and address faults give SIGSEGV.
    pub fn fault(self: *AddressSpace, va: u64, write: bool, execute: bool) FaultError!void {
        _ = try self.resolveUserFault(va, write, execute);
    }

    /// Resolve the translation and return whether storage supplied the page.
    pub fn resolveUserFault(self: *AddressSpace, va: u64, write: bool, execute: bool) FaultError!bool {
        const page = try self.pin(va, write, execute);
        _ = frame.decRef(page.phys);
        return page.from_storage;
    }

    /// Resolve a usercopy access with SUM clear. The caller releases the pin.
    pub fn pinUserPageForCopy(self: *AddressSpace, va: u64, write: bool) ?PhysAddr {
        return (self.pin(va, write, false) catch return null).phys;
    }

    /// A stable HHDM view for an atomic user word or one page of copyout.
    /// The VM lock prevents fork, revocation or replacement during the store.
    pub const LockedPage = struct {
        space: *AddressSpace,
        guard: spinlock.IrqGuard,
        phys: PhysAddr,
        shared: bool,

        /// End the nonblocking access before any allocation or sleep.
        pub fn unlock(self: LockedPage) void {
            self.space.lock.unlock(self.guard);
        }
    };

    /// Resolve faults outside the spinlock, then revalidate the translation.
    pub fn lockUserPage(self: *AddressSpace, va: u64, write: bool) ?LockedPage {
        const page = mem.alignBackward(u64, va, page_size);
        while (true) {
            const pa = self.pinUserPageForCopy(va, write) orelse return null;
            const guard = self.lock.lock();
            // If the mapping survived, its own reference now covers this access.
            _ = frame.decRef(pa);
            if (self.pt_root.queryLeaf4k(VirtAddr.fromInt(page))) |leaf| {
                if (leaf.phys.value == pa.value and leaf.flags.user and
                    (if (write) leaf.flags.writable else leaf.flags.readable))
                {
                    return .{ .space = self, .guard = guard, .phys = pa, .shared = self.findVmaLocked(page).?.shared };
                }
            }
            self.lock.unlock(guard);
        }
    }

    fn pin(self: *AddressSpace, va: u64, write: bool, execute: bool) FaultError!LoadedPage {
        if (va < user_va_min or va >= user_va_max) return error.InvalidAccess;
        const page = mem.alignBackward(u64, va, page_size);
        const virt = VirtAddr.fromInt(page);
        var pager: *Pager = undefined;
        var offset: u64 = undefined;
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            const vma = self.findVmaLocked(page) orelse return error.InvalidAccess;
            if (if (execute) !vma.executable else if (write) !vma.writable else !vma.readable) return error.InvalidAccess;
            if (page >= vma.backed_end) return error.BusError;
            var leaf = self.pt_root.queryLeaf4k(virt);
            if (vma.pager == null and (leaf == null or (write and leaf.?.flags.cow))) {
                if (!self.resolveFaultLocked(page, write)) return error.InvalidAccess;
                leaf = self.pt_root.queryLeaf4k(virt);
            }
            if (leaf) |pte| {
                if (!pte.flags.user or (if (execute) !pte.flags.executable else if (write) !pte.flags.writable else !pte.flags.readable)) return error.InvalidAccess;
                frame.incRef(pte.phys);
                return .{ .phys = pte.phys };
            }
            pager = vma.pager orelse return error.InvalidAccess;
            offset = vma.file_offset + (page - vma.start);
        }

        // A sibling can detach and free the provider while this fault
        // sleeps. Revalidate before dereferencing it or installing an alias.
        if (!hal.Cpu.irqEnabled() or percpu.current().spinlock_depth != 0) return error.InvalidAccess;
        self.mapping_mutex.lock();
        defer self.mapping_mutex.unlock();
        {
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            const vma = self.findVmaLocked(page) orelse return error.InvalidAccess;
            if (vma.pager != pager or vma.file_offset + (page - vma.start) != offset) return error.InvalidAccess;
            if (if (execute) !vma.executable else if (write) !vma.writable else !vma.readable) return error.InvalidAccess;
            if (self.pt_root.queryLeaf4k(virt)) |pte| {
                frame.incRef(pte.phys);
                return .{ .phys = pte.phys };
            }
        }
        pager.mutex.lock();
        defer pager.mutex.unlock();
        const loaded = pager.load(pager, offset) orelse return error.BusError;
        const pa = loaded.phys;
        {
            pager.aliases.ensureUnusedCapacity(pager.allocator, 1) catch return error.BusError;
            const guard = self.lock.lock();
            defer self.lock.unlock(guard);
            const vma = self.findVmaLocked(page) orelse return error.InvalidAccess;
            if (vma.pager != pager or vma.file_offset + (page - vma.start) != offset) return error.InvalidAccess;
            self.installPageLocked(virt, pa, vma.toPageFlags(false)) catch return error.BusError;
            frame.incRef(pa);
            pager.aliases.appendAssumeCapacity(.{ .space = self, .va = page, .offset = offset });
            hal.Mmu.flushLocal(virt);
            frame.incRef(pa);
            return loaded;
        }
    }

    fn resolveFaultLocked(self: *AddressSpace, page_va: u64, is_write: bool) bool {
        const vma = self.findVmaLocked(page_va) orelse return false;
        if (is_write and !vma.writable) return false;

        const virt = VirtAddr.fromInt(page_va);
        if (self.pt_root.queryLeaf4k(virt)) |leaf| {
            if (!is_write) return leaf.flags.user and leaf.flags.readable;
            if (leaf.flags.writable) return true;
            if (!leaf.flags.cow) return false;

            const rw_flags = vma.toPageFlags(false);
            const rc = frame.refCount(leaf.phys);
            if (rc == 1) {
                // Sole owner (`.acquire` load synchronizes with any peer's `.acq_rel` decRef): promote in place.
                self.pt_root.remap4k(virt, leaf.phys, rw_flags) catch return false;
                if (self.shared_root) hal.Mmu.flushShared(virt, page_size);
                return true;
            }

            // Shared CoW frame (`rc > 1`): copy FIRST, remap SECOND, decRef THIRD to preserve SMP ordering.
            const new_pa = frame.allocPages(0) orelse return false;
            @memcpy(new_pa.toManyPtr(u8)[0..page_size], leaf.phys.toManyPtr(u8)[0..page_size]);
            self.pt_root.remap4k(virt, new_pa, rw_flags) catch {
                _ = frame.decRef(new_pa);
                return false;
            };
            if (self.shared_root) hal.Mmu.flushShared(virt, page_size);
            _ = frame.decRef(leaf.phys);
            return true;
        }

        std.debug.assert(vma.pager == null);
        // Unmapped page inside a valid VMA: demand-allocate a zeroed frame.
        const pa = frame.allocZeroedPage() orelse return false;
        self.installPageLocked(virt, pa, vma.toPageFlags(false)) catch {
            _ = frame.decRef(pa);
            return false;
        };
        return true;
    }

    fn findVmaLocked(self: *const AddressSpace, va: u64) ?VmaRegion {
        for (self.vmas.items) |vma| {
            if (va >= vma.start and va < vma.end) return vma;
        }
        return null;
    }

    fn overlapsAnyLocked(self: *const AddressSpace, start: u64, end: u64) bool {
        for (self.vmas.items) |vma| {
            if (start < vma.end and end > vma.start) return true;
        }
        return false;
    }

    fn extendBrkLocked(self: *AddressSpace, old_end: u64, new_end: u64) AddressSpaceError!void {
        // A protection change may have split the heap into several regions.
        // Only extend a writable heap tail contiguous with the old break.
        for (self.vmas.items) |*vma| {
            if (vma.heap and vma.end == old_end and vma.readable and vma.writable) {
                vma.end = new_end;
                return;
            }
        }
        try self.vmas.append(self.allocator, .{
            .start = old_end,
            .end = new_end,
            .readable = true,
            .writable = true,
            .executable = false,
            .heap = true,
        });
    }

    fn findMmapGapLocked(self: *const AddressSpace, aligned_len: usize) ?u64 {
        const limit = user_stack_top - footprint.max_stack - page_size;
        if (aligned_len > limit - user_mmap_base) return null;
        var candidate = self.mmap_cursor;
        var attempts: usize = 0;
        while (attempts < 4096) : (attempts += 1) {
            const end = std.math.add(u64, candidate, aligned_len) catch break;
            if (end > limit) {
                candidate = user_mmap_base;
                continue;
            }
            if (!self.overlapsAnyLocked(candidate, end)) return candidate;
            // Jump past the overlapping VMA.
            for (self.vmas.items) |vma| {
                if (candidate < vma.end and end > vma.start) {
                    candidate = align_util.alignUp(@intCast(vma.end), page_size);
                    break;
                }
            }
        }
        return null;
    }

    fn unmapPagesRangeLocked(self: *AddressSpace, start_va: u64, end_va: u64) void {
        var va = start_va;
        // Keep revoked frames alive until every hart has dropped its old
        // translation. Batching bounds both kernel stack use and remote translation fences.
        while (va < end_va) {
            var retired: [32]PhysAddr = undefined;
            var count: usize = 0;
            const start = va;
            while (va < end_va and count < retired.len) : (va += page_size) {
                const phys = self.removePageLocked(VirtAddr.fromInt(va)) catch continue;
                retired[count] = phys;
                count += 1;
            }
            if (self.shared_root and count != 0) hal.Mmu.flushShared(VirtAddr.fromInt(start), va - start);
            for (retired[0..count]) |phys| _ = frame.decRef(phys);
        }
    }

    fn unmapRangeLocked(self: *AddressSpace, start_va: u64, end_va: u64) AddressSpaceError!void {
        // A contiguous cut can split at most one VMA. Reserve its right
        // half before dropping frames, so OOM leaves the old mapping intact.
        if (self.findVmaLocked(start_va)) |region| {
            if (start_va > region.start and end_va < region.end) try self.vmas.ensureUnusedCapacity(self.allocator, 1);
        }

        var idx: usize = 0;
        while (idx < self.vmas.items.len) {
            const vma = self.vmas.items[idx];
            if (end_va <= vma.start or start_va >= vma.end) {
                idx += 1;
                continue;
            }

            self.usage = self.usage.minus(vma.charge(vma.overlap(start_va, end_va)));
            // FileMappings has detached the resident subset under the provider mutex.
            if (vma.pager == null) self.unmapPagesRangeLocked(@max(start_va, vma.start), @min(end_va, vma.residentLimit()));
            if (start_va <= vma.start and end_va >= vma.end) {
                _ = self.vmas.swapRemove(idx);
            } else if (start_va <= vma.start and end_va < vma.end) {
                if (vma.pager != null) self.vmas.items[idx].file_offset += end_va - vma.start;
                self.vmas.items[idx].start = end_va;
                idx += 1;
            } else if (start_va > vma.start and end_va >= vma.end) {
                self.vmas.items[idx].end = start_va;
                idx += 1;
            } else {
                // Split VMA in the middle into left + right halves.
                var right = vma;
                right.start = end_va;
                if (right.pager != null) right.file_offset += end_va - vma.start;
                self.vmas.items[idx].end = start_va;
                self.vmas.appendAssumeCapacity(right);
                idx += 1;
            }
        }
    }
};
