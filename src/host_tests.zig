//! Host-side unit test entry aggregating all architecture-independent kernel modules.
//!
//! Keeps module root at `src/` so relative cross-package imports (e.g.
//! `mm/addr.zig` -> `../lib/align.zig`) remain within the module boundary.

comptime {
    _ = @import("lib/align.zig");
    _ = @import("lib/bitmap.zig");
    _ = @import("lib/ring_buffer.zig");
    _ = @import("mm/addr.zig");
}
