//! Host entry for user unit tests. Import each module once in a single test binary.
//! Tests own their fixtures and never start the guest.

comptime {
    _ = @import("apps/cpu_args.zig");
    _ = @import("apps/file_mode.zig");
    _ = @import("apps/limit_args.zig");
    _ = @import("apps/lock_args.zig");
    _ = @import("apps/monitor_args.zig");
    _ = @import("apps/priority_args.zig");
    _ = @import("apps/recording.zig");
    _ = @import("apps/service_policy.zig");
    _ = @import("apps/shell_parser.zig");
    _ = @import("apps/shell_pipeline.zig");
    _ = @import("apps/tail_args.zig");
    _ = @import("apps/timeout_args.zig");
    _ = @import("sdk/datetime.zig");
    _ = @import("sdk/dns.zig");
    _ = @import("sdk/http.zig");
    _ = @import("sdk/ipv4.zig");
    _ = @import("sdk/ipv6.zig");
    _ = @import("sdk/locks.zig");
    _ = @import("sdk/logs.zig");
    _ = @import("sdk/notify.zig");
    _ = @import("sdk/pci.zig");
    _ = @import("sdk/routes.zig");
    _ = @import("sdk/syslog_record.zig");
}
