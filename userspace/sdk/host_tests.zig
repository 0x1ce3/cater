//! Host entry for pure Cater SDK tests. Each test owns its buffers
//! and cannot invoke a guest system call.

comptime {
    _ = @import("command_line.zig");
    _ = @import("datetime.zig");
    _ = @import("decimal.zig");
    _ = @import("dns.zig");
    _ = @import("duration.zig");
    _ = @import("http.zig");
    _ = @import("ipv4.zig");
    _ = @import("ipv6.zig");
    _ = @import("locks.zig");
    _ = @import("logs.zig");
    _ = @import("notify.zig");
    _ = @import("pci.zig");
    _ = @import("routes.zig");
    _ = @import("signal_arg.zig");
    _ = @import("syslog_record.zig");
}
