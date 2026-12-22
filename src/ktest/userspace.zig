//! Kernel integration tests for userspace. The test thread owns the fixtures.
//! Workers publish completion before the next suite can reuse resources.

const std = @import("std");
const hal = @import("../hal/hal.zig");
const log = @import("../ke/log.zig");
const mm_frame = @import("../mm/frame.zig");
const proc_mod = @import("../subsystems/proc/process.zig");
const posix_abi = @import("../abi/posix.zig");

/// Reap a faulting process without leaking frames.
pub fn testUmodeIsolationAndFaultContainment() void {

    // First run warms slab caches for Process/Thread/FileObject; second run asserts zero frame leaks.
    const warmup = proc_mod.spawnRawUmodeTest("umode-warmup", std.mem.sliceAsBytes(&hal.TestImages.rogue_umode_code)) catch
        @panic("ktest[7]: warmup spawnRawUmodeTest failed");
    if (proc_mod.waitAndReapKernelChild(warmup) != posix_abi.SIGSEGV) {
        @panic("ktest[7]: warmup expected SIGSEGV");
    }

    const before_free = mm_frame.globalStats().free_frames;
    const child = proc_mod.spawnRawUmodeTest("umode-fault-test", std.mem.sliceAsBytes(&hal.TestImages.rogue_umode_code)) catch
        @panic("ktest[7]: spawnRawUmodeTest failed");
    const wstatus = proc_mod.waitAndReapKernelChild(child);
    if (wstatus != posix_abi.SIGSEGV) {
        log.err(.ktest, "ktest[7]: expected SIGSEGV (11), got wstatus={d}", .{wstatus});
        @panic("ktest[7]: unexpected U-mode fault status");
    }

    const after_free = mm_frame.globalStats().free_frames;
    if (after_free != before_free) {
        log.err(.ktest, "ktest[7]: frame leak after reaping U-mode process ({d} -> {d})", .{ before_free, after_free });
        @panic("ktest[7]: frame leak after U-mode process reap");
    }

    proc_mod.resetPidCounterIfEmpty();
    log.info(.ktest, "[PASS 7/8] Hardware U-mode (SPP=0) tp reload, kernel isolation & zero-leak fault reaping (sig={d})", .{
        wstatus,
    });
}

/// Dispatch both syscall personalities in a single process.
pub fn testDualSyscallPersonalities() void {
    const child = proc_mod.spawnRawUmodeTest("umode-dual-abi", std.mem.sliceAsBytes(&hal.TestImages.dual_syscall_code)) catch
        @panic("ktest[8]: spawnRawUmodeTest failed");
    const wstatus = proc_mod.waitAndReapKernelChild(child);
    const exit_code = (wstatus >> 8) & 0xFF;
    if (exit_code != 42) {
        log.err(.ktest, "ktest[8]: expected exit_code=42, got wstatus=0x{x} (code={d})", .{ wstatus, exit_code });
        @panic("ktest[8]: dual personality U-mode syscall check failed");
    }

    proc_mod.resetPidCounterIfEmpty();
    log.info(.ktest, "[PASS 8/8] Dual syscall personalities (POSIX getpid/exit_group + Native sys_info -EFAULT, code={d})", .{
        exit_code,
    });
}
