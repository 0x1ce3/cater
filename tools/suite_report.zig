//! Host-side QEMU suite verification. Scan a single boot transcript in
//! order, checking both the advertised test count and each suite's title.
//! All state belongs to the caller and no host resources are needed.

const std = @import("std");
const mem = std.mem;

/// Clock policies for boot-time calibration and test source selection.
pub const Clock = enum { auto, firmware, uptime };

/// Verify the selected source and the Unix origin before accepting a boot.
/// The UEFI date can differ from the RTC even on the same virtual machine.
pub fn clockMatches(output: []const u8, policy: Clock) bool {
    const label = "Wall clock source=";
    const tail = output[(mem.indexOf(u8, output, label) orelse return false) + label.len ..];
    const source = switch (policy) {
        .auto => "rtc",
        .firmware => "firmware",
        .uptime => "uptime",
    };
    if (!mem.startsWith(u8, tail, source)) return false;
    const prefix = " epoch_us=";
    if (!mem.startsWith(u8, tail[source.len..], prefix)) return false;
    const number = tail[source.len + prefix.len ..];
    const end = mem.indexOfAny(u8, number, "\r\n\x1b") orelse number.len;
    const stamp = std.fmt.parseInt(u64, number[0..end], 10) catch return false;
    return switch (policy) {
        // Headless boots start at 2024-02-29 12:00:00 UTC before UEFI.
        .auto => stamp / 1_000_000 >= 1_709_208_000 and stamp / 1_000_000 < 1_709_208_300,
        .firmware => stamp > 0 and stamp % 1_000_000 == 0,
        .uptime => stamp == 0,
    };
}

test "boot reports distinguish RTC, whole-second firmware and no clock" {
    const t = std.testing;
    const sample = "Wall clock source=rtc epoch_us=1709208003123456\r\n";
    try t.expect(clockMatches(sample, .auto));
    try t.expect(!clockMatches(sample, .firmware));
    try t.expect(!clockMatches("Wall clock source=rtc epoch_us=1709208300000000", .auto));
    try t.expect(clockMatches("Wall clock source=firmware epoch_us=1709208000000000", .firmware));
    try t.expect(!clockMatches("Wall clock source=firmware epoch_us=0", .firmware));
    try t.expect(clockMatches("Wall clock source=uptime epoch_us=0", .uptime));
    try t.expect(!clockMatches("Wall clock source=uptime epoch_us=", .uptime));
}

/// Return the first incorrect or missing marker, including the final summary.
pub fn mismatch(output: []const u8, first: bool, rng: bool) ?usize {
    const titles = [_][]const u8{
        "U-mode PID 1",
        "Dynamic memory",
        "VFS (",
        "Copy-on-Write fork",
        "execve(/bin/echo)",
        "U-mode fault containment",
        "Cater Native ABI",
        if (first) "FAT32 saved" else "FAT32 restored",
        "VirtIO Ethernet, ARP and ICMP",
        "DHCP, UDP and DNS",
        "TCP streams",
        "POSIX socket descriptors",
        "UDP sockets",
        "Parallel TCP",
        "TCP capacity",
        "TCP listeners",
        "Echo server",
        "Descriptor readiness",
        "Nonblocking sockets",
        "Event-driven echo",
        "Connected UDP",
        "UDP messages",
        "UDP echo service",
        "DNS TCP fallback and UDP client",
        "UDP batches",
        "TCP transfers",
        "Event waits",
        "Stream messages",
        "Mixed echo",
        if (first) "FAT32 moves saved" else "FAT32 moves restored",
        if (first) "File mappings saved" else "File mappings restored",
        "Directory descriptors and moved working directories",
        if (first) "File tools saved" else "File tools restored and cleaned",
        "Live resize, remote invalidation and SIGBUS",
        if (first) "Paging saved (73 pages, 64 resident)" else "Paging restored and cleaned (73 pages, 64 resident)",
        "Linux musl startup",
        if (first) "BusyBox saved (8211 bytes)" else "BusyBox restored and cleaned (8211 bytes)",
        "BusyBox shell",
        "Linux signals",
        if (rng) "VirtIO entropy" else "Entropy unavailable",
        "Dynamic musl",
        "Private mappings",
        "Linux pthreads",
        "Linux futex",
        "Linux thread groups",
        "Cater threads",
        "IPv4 UDP controls",
        "Local socket pairs",
        "Local rights",
        "Local lifetime",
        "Local SDK",
        "Local names",
        "Local datagrams",
        "Named socket lifetime",
        "Named socket SDK",
        "Local socket inventory",
        "Linux eventfd",
        "Linux timerfd",
        "Linux epoll",
        "Linux epoll waits",
        "Event SDK",
        "Event tools",
        "Linux pselect",
        "Linux signalfd",
        "Signal descriptor lifetime",
        "Signal descriptor threads",
        "Signal SDK",
        "Timed commands",
        "Signal forwarding",
        "Process groups",
        "Child waits",
        "Group signals",
        "Process snapshots",
        "Session commands",
        "Group deadlines",
        "Terminal modes",
        "Terminal groups",
        "Serial input",
        "Shell jobs",
        "CPU clocks",
        "Resource usage",
        "Child usage",
        "Command timing",
        "Shared process images",
        "Program launch",
        "Interval timers",
        "POSIX timers",
        "CPU timers",
        "Timer lifetime",
        "CPU sleeps",
        "CPU budgets",
        "Resource limits",
        "Descriptor limits",
        "File size limits",
        "Positional vectors",
        "Task limits",
        "CPU limits",
        "Limit commands",
        "Memory snapshots",
        "Mapping limits",
        "File mapping limits",
        "Concurrent memory limits",
        "Image limits",
        "Memory commands",
        "Affinity SDK",
        "Group affinity",
        "Linux affinity",
        "Concurrent migrations",
        "Remote affinity",
        "Affinity commands",
        "Scheduling SDK",
        "Linux scheduling policies",
        "Nice ceilings",
        "Scheduling inheritance",
        "Weighted CPU shares",
        "Scheduling commands",
        "PTY SDK",
        "PTY launch",
        "Linux PTY paths",
        "PTY sessions",
        "PTY jobs",
        "PTY packets",
        "PTY backpressure",
        "PTY allocation",
        "Terminal commands",
        "Recorded shell",
        "Session recording",
        "BusyBox timing",
        "Recording validation",
        "Recorder resize",
        "Binary playback",
        "Recorder shutdown",
        "Persistent recordings",
        "Procfs directories",
        "Descriptor links",
        "Process retirement",
        "Thread directories",
        "Procfs concurrency",
        "Procfs SDK",
        "Descriptor inventory",
        "BusyBox process views",
        "System records",
        "System CPU load",
        "System memory",
        "System counter concurrency",
        "Native system counters",
        "System tools",
        "Process monitor",
        "BusyBox system tools",
        "Wall clocks",
        "Hardware clocks",
        "Real-time waits",
        "Real-time timers",
        "UTC calendar tools",
        "Clock SDK and BusyBox",
        "File times",
        "File time errors",
        "Concurrent timestamp pairs",
        "FAT32 time fields",
        "File time commands",
        "Timestamp copies",
        "BusyBox timestamps",
        "Persistent timestamps",
        "IPv4 loopback",
        "Local datagrams",
        "Loopback packet info",
        "Local streams",
        "Loopback backlog",
        "Concurrent loopback",
        "Local UDP echo",
        "Local TCP echo",
        "UDP memberships",
        "Multicast options",
        "Shared UDP ports",
        "Membership lifetime",
        "Broadcast permission",
        "Multicast concurrency",
        "Group interfaces",
        "UDP group commands",
        "IPv6 interface state",
        "IPv6 SDK",
        "IPv6 socket names",
        "IPv6 UDP loopback",
        "IPv6 control messages",
        "IPv6 multicast filters",
        "IPv6 message batches",
        "IPv6 concurrent clients",
        "IPv6 commands",
        "IPv6 native streams",
        "IPv6 TCP handshake",
        "Dual family socket isolation",
        "IPv6 stream errors",
        "IPv6 flow control",
        "IPv6 parallel streams",
        "IPv6 clients and servers",
        "Dual family echo service",
        "Interface snapshots",
        "Socket device binding",
        "Network file snapshots",
        "Interface diagnostics",
        "Device-bound dual family service",
        "Linux interface enumeration",
        "Routing socket lifecycle",
        "Multipart routing dumps",
        "Routing error replies",
        "Concurrent network enumeration",
        "Linux route queries",
        "Cater route SDK",
        "Route diagnostics",
        "PCI memory inventory",
        "PCI command selection",
        "PCI bus ownership",
        "Interrupt routes",
        "Interrupt diagnostics",
        "PCI interrupt bindings",
        "PCI interrupt diagnostics",
        "Pipe SDK",
        "Range copy SDK",
        "Splice SDK",
        "Transfer tools",
        "Linux copy ranges",
        "Linux pipe vectors",
        "Linux splice streams",
        "Linux pipe contention",
        "Linux transfer limits",
        "Linux transfer interruption",
        "Linux transfer concurrency",
        "Linux TCP splice",
        "Record lock SDK",
        "Description lock SDK",
        "Lock commands",
        "Persistent advisory locks",
        "Linux record ranges",
        "Linux process locks",
        "Linux description locks",
        "Linux lock waits",
        "Linux lock interruption",
        "Concurrent file locking",
        "Lock table capacity",
        "Linux lock lifetime",
        "File notification SDK",
        "File activity",
        "Persistent notifications",
        "File event commands",
        "Tail selections",
        "Tail descriptor following",
        "Tail name following",
        "Linux notification setup",
        "Linux inode activity",
        "Linux notification moves",
        "Notification records",
        "Notification handoff",
        "Notification capacity",
        "Concurrent notification readers",
        "Notification signals",
        "Notification lifetime",
        "Kernel log SDK",
        "Log replay commands",
        "Log sender commands",
        "Foreground log receiver",
        "BusyBox system logging",
        "Persistent log rotation",
        "Linux log actions",
        "Independent log readers",
        "Shared kernel log",
        "Log snapshot boundaries",
        "Log copy faults",
        "Kernel log overrun",
        "Log wait and restart",
        "Concurrent system logging",
        "Local log endpoints",
        "Musl syslog",
        "GNU loader",
        "GNU getconf",
        "GNU pthreads",
        "GNU fork",
        "Clone3 version",
        "Futex wake operation",
        "Futex vectors",
    };
    return check(output, &titles);
}

/// Match the kernel report before PID 1 takes over the console.
pub fn kernelMismatch(output: []const u8) ?usize {
    const titles = [_][]const u8{
        "SMP topology",    "Buddy PMM", "8 preemptive workers", "ObjectHeader",
        "Per-process CoW", "VFS (",     "Hardware U-mode",      "Dual syscall personalities",
    };
    const boundary = mem.indexOf(u8, output, "[UTEST]") orelse output.len;
    return matchReport(output[0..boundary], &titles, "[ktest]", "Kernel");
}

fn check(output: []const u8, titles: []const []const u8) ?usize {
    return matchReport(output, titles, "[UTEST]", "U-Mode");
}

fn matchReport(output: []const u8, titles: []const []const u8, comptime tag: []const u8, comptime mode: []const u8) ?usize {
    var tail = output;
    var buffer: [128]u8 = undefined;
    for (titles, 1..) |title, index| {
        const at = mem.indexOf(u8, tail, tag ++ " [PASS ") orelse return index;
        const marker = std.fmt.bufPrint(&buffer, tag ++ " [PASS {d}/{d}] {s}", .{ index, titles.len, title }) catch unreachable;
        if (!mem.startsWith(u8, tail[at..], marker)) return index;
        tail = tail[at + marker.len ..];
    }
    const summary = std.fmt.bufPrint(&buffer, tag ++ " === All {d} " ++ mode ++ " Integration Suites Passed ===", .{titles.len}) catch unreachable;
    if (mem.indexOf(u8, tail, tag ++ " [PASS ") != null or mem.indexOf(u8, tail, summary) == null)
        return titles.len + 1;
    return null;
}

test "suite reports reject skips, duplicates, wrong totals, incorrect titles and missing summaries" {
    const t = std.testing;
    const titles = [_][]const u8{ "first", "next" };
    const a = "[UTEST] [PASS 1/2] first message\n";
    const b = "[UTEST] [PASS 2/2] next message\n";
    const end = "[UTEST] === All 2 U-Mode Integration Suites Passed ===\n";
    try t.expect(check(a ++ "other diagnostics\n" ++ b ++ end, &titles) == null);
    try t.expectEqual(1, check(b ++ end, &titles).?);
    try t.expectEqual(2, check(a ++ a ++ b ++ end, &titles).?);
    try t.expectEqual(2, check(a ++ "[UTEST] [PASS 2/3] next\n" ++ end, &titles).?);
    try t.expectEqual(2, check(a ++ "[UTEST] [PASS 2/2] wrong\n" ++ end, &titles).?);
    try t.expectEqual(3, check(a ++ b, &titles).?);
    try t.expectEqual(3, check(a ++ b ++ b ++ end, &titles).?);
}

test "kernel reports require all eight markers in order before PID 1" {
    const t = std.testing;
    const a = "[ktest] [PASS 1/8] SMP topology\n";
    const b = "[ktest] [PASS 2/8] Buddy PMM\n";
    const rest = "[ktest] [PASS 3/8] 8 preemptive workers\n[ktest] [PASS 4/8] ObjectHeader\n" ++
        "[ktest] [PASS 5/8] Per-process CoW\n[ktest] [PASS 6/8] VFS (\n" ++
        "[ktest] [PASS 7/8] Hardware U-mode\n[ktest] [PASS 8/8] Dual syscall personalities\n";
    const end = "[ktest] === All 8 Kernel Integration Suites Passed ===\n";
    try t.expect(kernelMismatch(a ++ b ++ rest ++ end ++ "[UTEST] start") == null);
    try t.expectEqual(1, kernelMismatch(b ++ a ++ rest ++ end).?);
    try t.expectEqual(2, kernelMismatch(a ++ a ++ b ++ rest ++ end).?);
    try t.expectEqual(2, kernelMismatch(a ++ rest ++ end).?);
    try t.expectEqual(2, kernelMismatch(a ++ "[ktest] [PASS 2/9] Buddy PMM\n").?);
    try t.expectEqual(9, kernelMismatch(a ++ b ++ rest ++ "[UTEST]" ++ end).?);
}

// Require actual pipelining without imposing a host-dependent speed threshold.
fn multipleSegments(output: []const u8) bool {
    const marker = "KiB/s each way, peak=";
    const start = mem.indexOf(u8, output, marker) orelse return false;
    const rest = output[start + marker.len ..];
    const end = mem.indexOfScalar(u8, rest, ' ') orelse return false;
    const peak = std.fmt.parseInt(u16, rest[0..end], 10) catch return false;
    return peak > 1460;
}

/// Verify the boot-specific lease, echo traffic, polling and pipelining.
pub fn networkMatches(output: []const u8, lease_marker: []const u8) bool {
    return mem.indexOf(u8, output, "Recv-Q Send-Q Local address") != null and
        mem.indexOf(u8, output, "us retransmits=") != null and
        mem.indexOf(u8, output, "ESTABLISHED") != null and
        mem.indexOf(u8, output, "idle 120 ms, 64 fds, scans=2 sleeps=1 signals=0 timeouts=1") != null and
        mem.indexOf(u8, output, "muxd: streams=2 datagrams=3 sleeps=") != null and
        mem.indexOf(u8, output, "tcp: 4 streams, 262156 sent, 262156 verified,") != null and
        multipleSegments(output) and
        mem.indexOf(u8, output, "CONNECTED") != null and
        mem.indexOf(u8, output, "udpechod: listening on 0.0.0.0:2223") != null and
        mem.indexOf(u8, output, "echod: listening on 0.0.0.0:2222 (epoll)") != null and
        mem.indexOf(u8, output, "(fork)") != null and
        mem.indexOf(u8, output, "LISTEN") != null and
        mem.indexOf(u8, output, lease_marker) != null;
}
