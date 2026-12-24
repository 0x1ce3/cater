//! Host build manifest shared by the image builder and cache cleaner.
//! Only exact names declared here can be treated as generated programs.

const Program = struct {
    name: []const u8,
    source: []const u8,
    test_only: bool = false,
};

/// Host-only serial terminal shared by physical targets.
pub const console: Program = .{ .name = "cater-console", .source = "tools/console/main.zig" };

/// Public executable names are independent of source directory layout.
pub const programs = [_]Program{
    .{ .name = "init", .source = "userspace/init/main.zig" },
    .{ .name = "sh", .source = "userspace/shell/main.zig" },
    .{ .name = "ls", .source = "userspace/apps/files/ls.zig" },
    .{ .name = "cp", .source = "userspace/apps/files/cp.zig" },
    .{ .name = "cmp", .source = "userspace/apps/files/cmp.zig" },
    .{ .name = "find", .source = "userspace/apps/files/find.zig" },
    .{ .name = "cat", .source = "userspace/apps/files/cat.zig" },
    .{ .name = "mmap", .source = "userspace/apps/files/mmap.zig" },
    .{ .name = "truncate", .source = "userspace/apps/files/truncate.zig" },
    .{ .name = "echo", .source = "userspace/apps/core/echo.zig" },
    .{ .name = "ping", .source = "userspace/apps/network/ping.zig" },
    .{ .name = "netinfo", .source = "userspace/apps/network/netinfo.zig" },
    .{ .name = "netstat", .source = "userspace/apps/network/netstat.zig" },
    .{ .name = "nslookup", .source = "userspace/apps/network/nslookup.zig" },
    .{ .name = "httpget", .source = "userspace/apps/network/httpget.zig" },
    .{ .name = "echod", .source = "userspace/services/echod.zig" },
    .{ .name = "muxd", .source = "userspace/services/muxd.zig" },
    .{ .name = "tcp", .source = "userspace/apps/network/tcp.zig" },
    .{ .name = "udp", .source = "userspace/apps/network/udp.zig" },
    .{ .name = "udpechod", .source = "userspace/services/udpechod.zig" },
    .{ .name = "lspci", .source = "userspace/apps/monitoring/lspci.zig" },
    .{ .name = "utest", .source = "userspace/tests/utest.zig", .test_only = true },
    .{ .name = "threads", .source = "userspace/apps/process/threads.zig" },
    .{ .name = "fdcat", .source = "userspace/apps/files/fdcat.zig" },
    .{ .name = "events", .source = "userspace/apps/process/events.zig" },
    .{ .name = "timeout", .source = "userspace/apps/process/timeout.zig" },
    .{ .name = "ps", .source = "userspace/apps/process/ps.zig" },
    .{ .name = "setsid", .source = "userspace/apps/process/setsid.zig" },
    .{ .name = "time", .source = "userspace/apps/process/time.zig" },
    .{ .name = "prlimit", .source = "userspace/apps/process/prlimit.zig" },
    .{ .name = "taskset", .source = "userspace/apps/process/taskset.zig" },
    .{ .name = "nice", .source = "userspace/apps/process/nice.zig" },
    .{ .name = "renice", .source = "userspace/apps/process/renice.zig" },
    .{ .name = "chrt", .source = "userspace/apps/process/chrt.zig" },
    .{ .name = "tty", .source = "userspace/apps/terminal/tty.zig" },
    .{ .name = "script", .source = "userspace/apps/terminal/script.zig" },
    .{ .name = "scriptreplay", .source = "userspace/apps/terminal/scriptreplay.zig" },
    .{ .name = "pfiles", .source = "userspace/apps/monitoring/pfiles.zig" },
    .{ .name = "free", .source = "userspace/apps/monitoring/free.zig" },
    .{ .name = "uptime", .source = "userspace/apps/monitoring/uptime.zig" },
    .{ .name = "vmstat", .source = "userspace/apps/monitoring/vmstat.zig" },
    .{ .name = "top", .source = "userspace/apps/monitoring/top.zig" },
    .{ .name = "date", .source = "userspace/apps/core/date.zig" },
    .{ .name = "stat", .source = "userspace/apps/files/stat.zig" },
    .{ .name = "touch", .source = "userspace/apps/files/touch.zig" },
    .{ .name = "irqstat", .source = "userspace/apps/monitoring/irqstat.zig" },
    .{ .name = "tee", .source = "userspace/apps/files/tee.zig" },
    .{ .name = "flock", .source = "userspace/apps/files/flock.zig" },
    .{ .name = "lslocks", .source = "userspace/apps/files/lslocks.zig" },
    .{ .name = "inotify", .source = "userspace/apps/files/inotify.zig" },
    .{ .name = "tail", .source = "userspace/apps/files/tail.zig" },
    .{ .name = "dmesg", .source = "userspace/apps/monitoring/dmesg.zig" },
    .{ .name = "logger", .source = "userspace/apps/core/logger.zig" },
    .{ .name = "syslogd", .source = "userspace/services/syslogd.zig" },
    .{ .name = "svc", .source = "userspace/init/svc.zig" },
    .{ .name = "ln", .source = "userspace/apps/files/ln.zig" },
    .{ .name = "chmod", .source = "userspace/apps/files/chmod.zig" },
    .{ .name = "readlink", .source = "userspace/apps/files/readlink.zig" },
};

/// Cache pruning uses the same names as the image builder.
pub const user_apps = blk: {
    var names: [programs.len][]const u8 = undefined;
    for (programs, 0..) |prog, i| names[i] = prog.name;
    break :blk names;
};

/// Host test roots. Zig caches their executables under a common name.
pub const host_tests = [_][]const u8{
    "abi/mod.zig",
    "kernel/host_tests.zig",
    "userspace/host_tests.zig",
    "userspace/sdk/host_tests.zig",
    "tools/host_tests.zig",
    "tools/disk/host_tests.zig",
    // Only the source scanner needs an uncached repository walk.
    "tools/checks/layers.zig",
};
