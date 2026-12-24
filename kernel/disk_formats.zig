//! Layer 3 disk format API for offline tools. Each caller supplies a device.
//! This module exposes no live mounts, scheduler, device discovery or VM state.

/// Block I/O contract.
pub const block = @import("drivers/block/device.zig");
/// On-disk recovery records.
pub const journal = @import("fs/block_journal.zig");
/// FatFs driver binding.
pub const fatfs = @import("fs/fat/fatfs.zig");
/// FAT name encoding.
pub const names = @import("fs/fat/vfat.zig");
/// Offline FAT namespace.
pub const volume = @import("fs/fat/volume.zig");
/// FAT transaction storage.
pub const storage = @import("fs/fat/storage.zig");
/// Allocation and directory checks.
pub const audit = @import("fs/fat/audit.zig");
/// FAT calendar fields.
pub const dates = @import("fs/fat/time.zig");
/// Filesystem timestamps.
pub const timestamps = @import("fs/vfs/timestamps.zig");
/// ext driver binding.
pub const ext = @import("fs/ext/lwext4.zig");

const std = @import("std");

fn allocationSource() std.mem.Allocator {
    if (@import("builtin").is_test) return std.testing.allocator;
    return std.heap.smp_allocator;
}

comptime {
    @import("fs/runtime.zig").bind(allocationSource);
}
