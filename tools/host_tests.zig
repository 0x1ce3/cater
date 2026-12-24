//! Host entry for tools unit tests. Import each module once in a single test binary.
//! Tests own their fixtures and never start the guest.

comptime {
    _ = @import("firmware.zig");
    _ = @import("group_link.zig");
    _ = @import("ipv6_link.zig");
    _ = @import("import_media.zig");
    _ = @import("irq_mode.zig");
    _ = @import("mkimage.zig");
    _ = @import("mktar.zig");
    _ = @import("ovmf.zig");
    _ = @import("prune.zig");
    _ = @import("suite_report.zig");
    _ = @import("terminal_script.zig");
}
