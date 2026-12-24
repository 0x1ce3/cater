//! Host build manifest shared by the image builder and cache cleaner.
//! Only exact names declared here can be treated as generated programs.

/// Freestanding apps installed under /bin.
pub const user_apps = [_][]const u8{
    "init",         "sh",       "ls",      "cp",       "cmp",      "find",    "cat",    "mmap",    "truncate",
    "echo",         "ping",     "netinfo", "netstat",  "nslookup", "httpget", "echod",  "muxd",    "tcp",
    "udp",          "udpechod", "lspci",   "utest",    "threads",  "fdcat",   "events", "timeout", "ps",
    "setsid",       "time",     "prlimit", "taskset",  "nice",     "renice",  "chrt",   "tty",     "script",
    "scriptreplay", "pfiles",   "free",    "uptime",   "vmstat",   "top",     "date",   "stat",    "touch",
    "irqstat",      "tee",      "flock",   "lslocks",  "inotify",  "tail",    "dmesg",  "logger",  "syslogd",
    "svc",          "ln",       "chmod",   "readlink",
};

/// Host test roots. Zig caches their executables under a common name.
pub const host_tests = [_][]const u8{
    "abi/mod.zig",
    "kernel/host_tests.zig",
    "userspace/host_tests.zig",
    "tools/host_tests.zig",
    "tools/disk/host_tests.zig",
    // Only the source scanner needs an uncached repository walk.
    "tools/checks/layers.zig",
};
