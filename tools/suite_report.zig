//! Host-side QEMU suite verification. Scan a single boot transcript in
//! order, checking both the advertised test count and each suite's title.
//! All state belongs to the caller and no host resources are needed.

const std = @import("std");
const mem = std.mem;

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
    };
    return check(output, &titles);
}

fn check(output: []const u8, titles: []const []const u8) ?usize {
    var tail = output;
    var buffer: [128]u8 = undefined;
    for (titles, 1..) |title, index| {
        const at = mem.indexOf(u8, tail, "[UTEST] [PASS ") orelse return index;
        const marker = std.fmt.bufPrint(&buffer, "[UTEST] [PASS {d}/{d}] {s}", .{ index, titles.len, title }) catch unreachable;
        if (!mem.startsWith(u8, tail[at..], marker)) return index;
        tail = tail[at + marker.len ..];
    }
    const summary = std.fmt.bufPrint(&buffer, "[UTEST] === All {d} U-Mode Integration Suites Passed ===", .{titles.len}) catch unreachable;
    if (mem.indexOf(u8, tail, "[UTEST] [PASS ") != null or mem.indexOf(u8, tail, summary) == null)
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
