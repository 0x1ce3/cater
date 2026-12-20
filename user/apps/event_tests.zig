//! User integration suites for Linux event descriptors. Each C probe owns
//! its descriptors and waits for all children before returning.

const cater = @import("cater");
const support = @import("test_support.zig");
const passed = support.passed;

fn both(option: [*:0]const u8, expected: []const u8) void {
    for ([_][*:0]const u8{ "/bin/musl-test", "/bin/dynamic-test" }) |path|
        support.captureTool(&.{ path, option }, null, 0, expected, true);
}

/// Check each Linux interface with statically and dynamically linked musl.
pub fn run() void {
    both("--eventfd", "musl eventfd passed\n");
    cater.io.writeAll(1, passed(57) ++ "Linux eventfd, semaphore reads, overflow, fork and rollback\n");
    both("--timerfd", "musl timerfd passed\n");
    cater.io.writeAll(1, passed(58) ++ "Linux timerfd, absolute and relative schedules, overruns and rearm\n");
}
