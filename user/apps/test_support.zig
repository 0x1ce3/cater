//! Userspace support for the U-mode integration suites. Child descriptors
//! and output buffers belong to a single test until its wait completes.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");

/// Number of guest suites required before poweroff.
pub const count = 240;

/// Generate a consistent progress marker for the host runner.
pub inline fn passed(comptime n: usize) []const u8 {
    return std.fmt.comptimePrint("[UTEST] [PASS {d}/{d}] ", .{ n, count });
}

/// Read-only `.rodata` sentinel used to verify `SUM=0` `usercopy` rejects writes to RO user memory.
pub const ro_sentinel: []const u8 = "CATER-RODATA-IMMUTABLE-GUARD-2026";

/// Stop QEMU with a failure status if the condition is false.
pub fn assert(cond: bool, msg: []const u8) void {
    if (!cond) {
        cater.io.eprint("[UTEST] FAIL: {s}\n", .{msg});
        cater.native.debugPoweroff(1);
    }
}

/// Capture both output streams from the actual installed command.
pub fn tool(argv: [:null]const ?[*:0]const u8, code: u8, expected: []const u8) void {
    captureTool(argv, null, code, expected, false);
}

/// Check optional input, exact or partial output, and the exit status.
pub fn captureTool(argv: [:null]const ?[*:0]const u8, input: ?[]const u8, code: u8, expected: []const u8, exact: bool) void {
    const api = cater.posix;
    var fds: [2]i32 = undefined;
    assert(api.pipe2(&fds, 0) == 0, "tool: pipe");
    var source: [2]i32 = undefined;
    if (input) |data| {
        assert(data.len <= 1024 and api.pipe2(&source, 0) == 0, "tool: input pipe");
        assert(api.write(source[1], data) == data.len and api.close(source[1]) == 0, "tool: input");
    }
    const pid = api.fork();
    assert(pid >= 0, "tool: fork");
    if (pid == 0) {
        _ = api.close(fds[0]);
        if (api.dup3(fds[1], 1, 0) != 1 or api.dup3(fds[1], 2, 0) != 2) api.exitGroup(126);
        _ = api.close(fds[1]);
        if (input != null) {
            if (api.dup3(source[0], 0, 0) != 0) api.exitGroup(126);
            _ = api.close(source[0]);
        }
        const envp = [_:null]?[*:0]const u8{"PATH=/bin"};
        _ = api.execve(argv[0].?, argv.ptr, &envp);
        api.exitGroup(127);
    }
    _ = api.close(fds[1]);
    if (input != null) _ = api.close(source[0]);
    var buf: [1024]u8 = undefined;
    var total: usize = 0;
    while (true) {
        assert(total < buf.len, "tool: too much output");
        const n = api.read(fds[0], buf[total..]);
        assert(n >= 0, "tool: capture");
        if (n == 0) break;
        total += @intCast(n);
    }
    _ = api.close(fds[0]);
    var status: i32 = -1;
    assert(api.wait4(@intCast(pid), &status, 0) == pid, "tool: wait");
    const matches = if (exact or expected.len == 0) mem.eql(u8, buf[0..total], expected) else mem.indexOf(u8, buf[0..total], expected) != null;
    if (!matches or status != @as(i32, code) << 8) {
        cater.io.eprint("tool {s} {s} status={d} output={s}\n", .{ mem.span(argv[0].?), if (argv.len > 1) mem.span(argv[1].?) else "", status, buf[0..total] });
        assert(false, "tool: tool result");
    }
}
