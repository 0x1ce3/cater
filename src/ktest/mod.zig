//! Kernel integration runner. A single kernel thread starts PID 1 after all checks pass.
//! Workers publish completion before the next suite can reuse resources.

const log = @import("../ke/log.zig");
const vfs = @import("../subsystems/vfs/mod.zig");
const proc_mod = @import("../subsystems/proc/process.zig");
const sifive_test = @import("../drivers/system/sifive_test.zig");

/// Entry point spawned on CPU 0 as a schedulable kernel thread when `-Dktest=true`.
pub fn runAll(_: usize) void {
    log.info(.ktest, "=== Starting Cater Kernel tests ===", .{});

    @import("smp.zig").testSmpAndIpi();
    @import("memory.zig").testMemoryAndVmar();
    @import("smp.zig").testPreemptiveThreadsAndMutex();
    @import("objects.zig").testObjectsAndChannelIpc();
    @import("memory.zig").testUserAddressSpaceCowAndUsercopy();
    @import("io.zig").testVfsAndPipes();
    @import("userspace.zig").testUmodeIsolationAndFaultContainment();
    @import("userspace.zig").testDualSyscallPersonalities();

    log.info(.ktest, "=== All 8 Kernel Integration Suites Passed ===", .{});
    if (vfs.exists("/bin/utest")) {
        log.info(.ktest, "Handing off to PID 1 /bin/utest in hardware U-mode...", .{});
        _ = proc_mod.spawnFromVfs(null, "/bin/utest", &.{"/bin/utest"}, &.{"PATH=/bin"}) catch |e| {
            log.fatal(.ktest, "Failed to spawn /bin/utest: {s}", .{@errorName(e)});
            @panic("ktest: failed to spawn /bin/utest");
        };
        return;
    }

    log.writeRaw("[KTEST] ALL TESTS PASSED\r\n");
    sifive_test.primary.passExit();
}
