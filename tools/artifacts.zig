//! Host build manifest shared by the image builder and cache cleaner.
//! Only exact names declared here can be treated as generated programs.

/// Freestanding apps installed under /bin.
pub const user_apps = [_][]const u8{
    "init",         "sh",       "ls",      "cp",      "cmp",      "find",    "cat",    "mmap",    "truncate",
    "echo",         "ping",     "netinfo", "netstat", "nslookup", "httpget", "echod",  "muxd",    "tcp",
    "udp",          "udpechod", "lspci",   "utest",   "threads",  "fdcat",   "events", "timeout", "ps",
    "setsid",       "time",     "prlimit", "taskset", "nice",     "renice",  "chrt",   "tty",     "script",
    "scriptreplay", "pfiles",   "free",    "uptime",  "vmstat",   "top",     "date",   "stat",    "touch",
    "irqstat",      "tee",      "flock",   "lslocks", "inotify",  "tail",    "dmesg",  "logger",  "syslogd",
};

/// Host test roots. Zig caches their executables under a common name.
pub const host_tests = [_][]const u8{
    "tools/mkimage.zig",
    "tools/mktar.zig",
    "tools/prune.zig",
    "tools/layers.zig",
    "tools/suite_report.zig",
    "tools/irq_mode.zig",
    "tools/terminal_script.zig",
    "tools/group_link.zig",
    "tools/ipv6_link.zig",
    "src/host_tests.zig",
    "user/apps/shell_parser.zig",
    "user/apps/shell_pipeline.zig",
    "user/apps/timeout_args.zig",
    "user/apps/lock_args.zig",
    "user/lib/notify.zig",
    "user/lib/logs.zig",
    "user/lib/syslog_record.zig",
    "user/apps/tail_args.zig",
    "user/lib/locks.zig",
    "user/apps/limit_args.zig",
    "user/apps/cpu_args.zig",
    "user/apps/priority_args.zig",
    "user/apps/recording.zig",
    "user/apps/monitor_args.zig",
    "user/lib/http.zig",
    "user/lib/ipv4.zig",
    "user/lib/ipv6.zig",
    "user/lib/routes.zig",
    "user/lib/pci.zig",
    "user/lib/dns.zig",
    "user/lib/datetime.zig",
};
