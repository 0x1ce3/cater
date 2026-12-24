//! Architecture-independent safe `usercopy` with permanent `sstatus.SUM == 0`.
//!
//! Layer 2 kernel boundary enforcing strict isolation between supervisor and
//! user memory: Cater NEVER enables hardware `SUM` in S-mode. Instead, all
//! copies to/from U-mode buffers validate canonical user bounds, resolve
//! writable CoW faults under `AddressSpace.lock`, pin each physical frame, and
//! copy through the Higher-Half Direct Map (HHDM), returning
//! `error.BadUserPointer` (`-EFAULT`) on any invalid or read-only user address.

const std = @import("std");
const addr = @import("addr.zig");
const frame = @import("frame.zig");
const address_space = @import("address_space.zig");
const align_util = @import("../lib/align.zig");

/// Process mapping owner used to translate user buffers.
pub const AddressSpace = address_space.AddressSpace;
const page_size = addr.page_size;

/// Errors returned when accessing user-supplied memory pointers.
pub const UserCopyError = error{
    BadUserPointer,
    NameTooLong,
};

/// An aligned 32-bit user word accessed only through its locked HHDM
/// translation. Callers must release the VM lock before sleeping.
pub const AtomicWord = struct {
    page: AddressSpace.LockedPage,
    ptr: *u32,
    address: u64,

    /// Validate the mapping and resolve CoW before taking any waiter lock.
    pub fn lock(space: *AddressSpace, address: u64, write: bool) error{ BadUserPointer, InvalidAlignment }!AtomicWord {
        if (address & 3 != 0) return error.InvalidAlignment;
        const page = space.lockUserPage(address, write) orelse return error.BadUserPointer;
        return .{
            .page = page,
            .ptr = @ptrCast(@alignCast(page.phys.toManyPtr(u8) + address % page_size)),
            .address = address,
        };
    }

    /// Observe a store by the thread that releases a userspace lock.
    pub fn load(self: AtomicWord) u32 {
        return @atomicLoad(u32, self.ptr, .acquire);
    }

    /// Release the VM guard after the final atomic access.
    pub fn unlock(self: AtomicWord) void {
        self.page.unlock();
    }

    /// Publish a TID or the exit-time zero at a writable address.
    pub fn store(space: *AddressSpace, address: u64, value: u32) !void {
        const word = try lock(space, address, true);
        defer word.unlock();
        @atomicStore(u32, word.ptr, value, .release);
    }
};

/// Destination for a synchronous stream read. The caller pins the process
/// and the stream reserves the bytes until deliver succeeds.
pub const ReadDestination = struct {
    space: *AddressSpace,
    address: u64,

    /// Copies the reserved bytes without holding a device lock.
    pub fn deliver(self: ReadDestination, bytes: []const u8) UserCopyError!void {
        return copyToUser(self.space, self.address, bytes);
    }
};

/// Copies `kernel_dst.len` bytes from user virtual address `user_src` into `kernel_dst`.
pub fn copyFromUser(as: *AddressSpace, kernel_dst: []u8, user_src: u64) UserCopyError!void {
    if (user_src >= address_space.user_va_max) return error.BadUserPointer;
    if (kernel_dst.len == 0) return;

    const end_va = std.math.add(u64, user_src, kernel_dst.len) catch return error.BadUserPointer;
    if (user_src < address_space.user_va_min or end_va > address_space.user_va_max) {
        return error.BadUserPointer;
    }

    var copied: usize = 0;
    while (copied < kernel_dst.len) {
        const cur_va = user_src + copied;
        const page_va = align_util.alignDown(@intCast(cur_va), page_size);
        const page_off: usize = @intCast(cur_va - page_va);
        const chunk = @min(page_size - page_off, kernel_dst.len - copied);

        const pa = as.pinUserPageForCopy(page_va, false) orelse return error.BadUserPointer;
        defer _ = frame.decRef(pa);

        const src_ptr = pa.toManyPtr(u8) + page_off;
        @memcpy(kernel_dst[copied .. copied + chunk], src_ptr[0..chunk]);
        copied += chunk;
    }
}

/// Copies `kernel_src` bytes into user virtual address `user_dst`, resolving CoW faults as needed.
pub fn copyToUser(as: *AddressSpace, user_dst: u64, kernel_src: []const u8) UserCopyError!void {
    if (user_dst >= address_space.user_va_max) return error.BadUserPointer;
    if (kernel_src.len == 0) return;

    const end_va = std.math.add(u64, user_dst, kernel_src.len) catch return error.BadUserPointer;
    if (user_dst < address_space.user_va_min or end_va > address_space.user_va_max) {
        return error.BadUserPointer;
    }

    var copied: usize = 0;
    while (copied < kernel_src.len) {
        const cur_va = user_dst + copied;
        const page_va = align_util.alignDown(@intCast(cur_va), page_size);
        const page_off: usize = @intCast(cur_va - page_va);
        const chunk = @min(page_size - page_off, kernel_src.len - copied);

        const page = as.lockUserPage(page_va, true) orelse return error.BadUserPointer;
        defer page.unlock();
        const dst_ptr = page.phys.toManyPtr(u8) + page_off;
        @memcpy(dst_ptr[0..chunk], kernel_src[copied .. copied + chunk]);
        copied += chunk;
    }
}

/// Copies a NUL-terminated C string from `user_cstr` into `buf`, returning the slice without NUL.
pub fn copyStringFromUser(as: *AddressSpace, user_cstr: u64, buf: []u8) UserCopyError![]const u8 {
    if (user_cstr < address_space.user_va_min or user_cstr >= address_space.user_va_max) {
        return error.BadUserPointer;
    }

    var pos: usize = 0;
    while (pos < buf.len) {
        const cur_va = std.math.add(u64, user_cstr, pos) catch return error.BadUserPointer;
        if (cur_va >= address_space.user_va_max) return error.BadUserPointer;

        const page_va = align_util.alignDown(@intCast(cur_va), page_size);
        const page_off: usize = @intCast(cur_va - page_va);
        const max_chunk = @min(page_size - page_off, buf.len - pos);

        const pa = as.pinUserPageForCopy(page_va, false) orelse return error.BadUserPointer;
        defer _ = frame.decRef(pa);

        const src = (pa.toManyPtr(u8) + page_off)[0..max_chunk];
        for (src) |b| {
            if (b == 0) return buf[0..pos];
            buf[pos] = b;
            pos += 1;
        }
    }
    return error.NameTooLong;
}

/// Reads a trivially copyable value of type `T` from user virtual address `user_src`.
pub fn readUserValue(comptime T: type, as: *AddressSpace, user_src: u64) UserCopyError!T {
    var val: T = undefined;
    try copyFromUser(as, std.mem.asBytes(&val), user_src);
    return val;
}

/// Writes a trivially copyable value of type `T` to user virtual address `user_dst`.
pub fn writeUserValue(comptime T: type, as: *AddressSpace, user_dst: u64, value: *const T) UserCopyError!void {
    try copyToUser(as, user_dst, std.mem.asBytes(value));
}
