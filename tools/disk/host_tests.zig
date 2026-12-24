//! Host-only volume tests. Each suite owns an independent block device.
//! No guest or persistent disk is attached to this executable.

comptime {
    _ = @import("paths.zig");
    _ = @import("lwext4_test.zig");
    _ = @import("volume_test.zig");
}
