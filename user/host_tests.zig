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
    _ = @import("lib/datetime.zig");
    _ = @import("lib/dns.zig");
    _ = @import("lib/http.zig");
    _ = @import("lib/ipv4.zig");
    _ = @import("lib/ipv6.zig");
    _ = @import("lib/locks.zig");
    _ = @import("lib/logs.zig");
    _ = @import("lib/notify.zig");
    _ = @import("lib/pci.zig");
    _ = @import("lib/routes.zig");
    _ = @import("lib/syslog_record.zig");
}
