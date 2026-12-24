//! Automated U-Mode Integration Self-Test Suite (`/bin/utest`).
//!
//! Runs serially as PID 1 in hardware user mode during
//! `zig build test-qemu`, verifying end-to-end userspace suites across both
//! `posix_linux` and `cater_native` personalities before powering off QEMU.

const std = @import("std");
const mem = std.mem;
const cater = @import("cater");
const support = @import("support.zig");

/// PID 1 `/bin/utest` entry point.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len == 2 and mem.eql(u8, args[1], "--terminal-worker")) return @import("terminal.zig").worker();
    if (args.len == 3 and mem.eql(u8, args[1], "--socket-child")) return @import("tcp.zig").socketChild(args[2]);
    cater.io.writeAll(1, "\n[UTEST] === Starting Cater U-Mode Integration Suite (PID 1) ===\n");
    @import("core.zig").checkPrivilegeAndUsercopy();
    @import("core.zig").checkDynamicMemoryAndWx();
    @import("core.zig").checkVfsAndMmapFile();
    @import("core.zig").checkCowForkAndWait4();
    @import("core.zig").checkExecvePipeAndPsAbi();
    @import("core.zig").checkUmodeFaultContainment();
    @import("core.zig").checkCaterNativeCapabilities();
    const first_boot = @import("storage.zig").checkStorage();
    @import("ethernet.zig").checkNetwork();
    @import("ethernet.zig").checkDns();
    @import("tcp.zig").checkTcp();
    @import("tcp.zig").checkSockets();
    @import("udp.zig").checkDatagrams();
    @import("tcp.zig").checkParallelTcp();
    @import("tcp.zig").checkTcpCapacity();
    @import("tcp.zig").checkListeners();
    @import("tcp.zig").checkEcho();
    @import("sockets.zig").checkPoll();
    @import("sockets.zig").checkNonblocking();
    @import("sockets.zig").checkEventServer();
    @import("udp.zig").checkPeers();
    @import("udp.zig").checkMessages();
    @import("udp.zig").checkUdpService();
    @import("udp.zig").checkResolver();
    @import("udp.zig").checkBatch();
    @import("tcp.zig").checkTransfers();
    @import("sockets.zig").checkWakeups();
    @import("tcp.zig").checkStreams();
    @import("sockets.zig").checkMixed();
    @import("storage.zig").checkMoves();
    @import("storage.zig").checkMappings();
    @import("storage.zig").checkDirectories();
    @import("storage.zig").checkTools();
    @import("storage.zig").checkResizing();
    @import("storage.zig").checkPaging();
    @import("linux.zig").run();
    @import("threads.zig").run();
    @import("udp.zig").checkControls();
    @import("local.zig").run();
    @import("events.zig").run();
    @import("job_control.zig").run();
    @import("terminal.zig").run();
    @import("usage.zig").run();
    @import("timers.zig").run();
    @import("limits.zig").run();
    @import("memory.zig").run();
    @import("affinity.zig").run();
    @import("scheduling.zig").run();
    @import("pty.zig").run();
    @import("recording.zig").run(first_boot);
    @import("procfs.zig").run();
    @import("monitor.zig").run();
    @import("clock.zig").run();
    @import("timestamps.zig").run(first_boot);
    @import("loopback.zig").run();
    @import("multicast.zig").run();
    @import("ipv6.zig").run();
    @import("tcp6.zig").run();
    @import("links.zig").run();
    @import("netlink.zig").run();
    @import("pci.zig").run();
    @import("irq.zig").run();
    @import("transfers.zig").run(first_boot);
    @import("locks.zig").run(first_boot);
    @import("notify.zig").run(first_boot);
    @import("logging.zig").run(first_boot);
    @import("glibc.zig").run();

    cater.io.writeAll(1, "[UTEST] === All " ++ std.fmt.comptimePrint("{d}", .{support.count}) ++ " U-Mode Integration Suites Passed ===\n");
    cater.io.writeAll(1, "[KTEST] ALL TESTS PASSED\n");
    cater.native.debugPoweroff(0);
}
