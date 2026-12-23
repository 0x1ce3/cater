//! Host entry point for layer 3 disk tools. Both codecs use the same
//! sector interface and each caller owns a separate offline device.

/// FAT32 integrity and replay inspection.
pub const fat = @import("fat_check.zig");
/// ext2 formatting and allocation checks.
pub const ext = @import("ext2_image.zig");
