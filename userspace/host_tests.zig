//! Host entry for command, shell and init unit tests. Import each module once in a single test binary.
//! Tests own their fixtures and never start the guest.

comptime {
    _ = @import("apps/files/file_mode.zig");
    _ = @import("apps/files/lock_args.zig");
    _ = @import("apps/files/tail_args.zig");
    _ = @import("apps/monitoring/args.zig");
    _ = @import("apps/process/cpu_args.zig");
    _ = @import("apps/process/limit_args.zig");
    _ = @import("apps/process/priority_args.zig");
    _ = @import("apps/process/timeout_args.zig");
    _ = @import("apps/terminal/recording.zig");
    _ = @import("init/policy.zig");
    _ = @import("shell/pipeline.zig");
}
