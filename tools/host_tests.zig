//! Host entry for tools unit tests. Import each module once in a single test binary.
//! Tests own their fixtures and never start the guest.

comptime {
    _ = @import("console/main.zig");
    _ = @import("qemu/firmware.zig");
    _ = @import("qemu/group_link.zig");
    _ = @import("qemu/ipv6_link.zig");
    _ = @import("qemu/import_media.zig");
    _ = @import("qemu/irq_mode.zig");
    _ = @import("image/mkimage.zig");
    _ = @import("image/mktar.zig");
    _ = @import("qemu/ovmf.zig");
    _ = @import("maintenance/prune.zig");
    _ = @import("qemu/suite_report.zig");
    _ = @import("qemu/terminal_script.zig");
}
