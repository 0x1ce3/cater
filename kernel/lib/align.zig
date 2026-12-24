//! Alignment and page-granularity arithmetic helpers.
//!
//! Pure freestanding utilities shared across boot, memory management, drivers,
//! and host tooling. All functions are side-effect free and host-unit-testable.

const std = @import("std");

/// Standard 4 KiB architectural base page size across 64-bit targets.
pub const page_size: usize = 4096;

/// Log2 of `page_size`.
pub const page_shift: u6 = 12;

/// Returns true if `value` is a non-zero power of two.
pub inline fn isPowerOfTwo(value: usize) bool {
    return value != 0 and (value & (value - 1)) == 0;
}

/// Returns true if `addr` is aligned to `alignment` (must be a power of two).
pub inline fn isAligned(addr: usize, alignment: usize) bool {
    std.debug.assert(isPowerOfTwo(alignment));
    return (addr & (alignment - 1)) == 0;
}

/// Rounds `addr` down to the nearest multiple of `alignment` (power of two).
pub inline fn alignDown(addr: usize, alignment: usize) usize {
    std.debug.assert(isPowerOfTwo(alignment));
    return addr & ~(alignment - 1);
}

/// Rounds `addr` up to the nearest multiple of `alignment` (power of two).
/// Returns `error.Overflow` if rounding up would wrap around `usize`.
pub inline fn alignUpChecked(addr: usize, alignment: usize) error{Overflow}!usize {
    std.debug.assert(isPowerOfTwo(alignment));
    const mask = alignment - 1;
    const sum = @addWithOverflow(addr, mask);
    if (sum[1] != 0) return error.Overflow;
    return sum[0] & ~mask;
}

/// Rounds `addr` up to the nearest multiple of `alignment` (power of two).
/// Asserts that no unsigned overflow occurs.
pub inline fn alignUp(addr: usize, alignment: usize) usize {
    return alignUpChecked(addr, alignment) catch unreachable;
}

/// Converts a byte length to the minimum number of base pages required to cover it.
pub inline fn bytesToPages(bytes: usize) usize {
    if (bytes == 0) return 0;
    return alignUp(bytes, page_size) >> page_shift;
}

/// Converts a page count to bytes.
pub inline fn pagesToBytes(pages: usize) usize {
    return pages << page_shift;
}

test "alignment helpers handle boundaries and overflow" {
    const testing = std.testing;
    try testing.expect(isPowerOfTwo(4096));
    try testing.expect(!isPowerOfTwo(0));
    try testing.expect(!isPowerOfTwo(3000));

    try testing.expect(isAligned(0, 4096));
    try testing.expect(isAligned(0x2000, 4096));
    try testing.expect(!isAligned(0x2001, 4096));

    try testing.expectEqual(@as(usize, 0x1000), alignDown(0x1FFF, 4096));
    try testing.expectEqual(@as(usize, 0x2000), alignUp(0x1001, 4096));
    try testing.expectEqual(@as(usize, 0x2000), alignUp(0x2000, 4096));
    try testing.expectError(error.Overflow, alignUpChecked(std.math.maxInt(usize), 4096));

    try testing.expectEqual(@as(usize, 0), bytesToPages(0));
    try testing.expectEqual(@as(usize, 1), bytesToPages(1));
    try testing.expectEqual(@as(usize, 1), bytesToPages(4096));
    try testing.expectEqual(@as(usize, 2), bytesToPages(4097));
    try testing.expectEqual(@as(usize, 16384), pagesToBytes(4));
}
