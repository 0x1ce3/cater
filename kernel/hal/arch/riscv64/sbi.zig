//! RISC-V Supervisor Binary Interface (SBI v2.0) firmware bindings.
//!
//! Provides typed `ecall` wrappers for SBI extensions required by S-mode
//! kernel operation: Base (`0x10`), Timer (`TIME`), Inter-Processor Interrupt
//! (`sPI`), Remote Fence (`RFNC`), Hart State Management (`HSM`), Debug
//! Console (`DBCN`), System Reset (`SRST`), and legacy console fallback.

const std = @import("std");

/// Standard SBI return value pair (`a0 = err`, `a1 = value`).
pub const SbiRet = struct {
    err: isize,
    value: usize,

    /// Returns true if the SBI call succeeded (`SBI_SUCCESS == 0`).
    pub inline fn isSuccess(self: SbiRet) bool {
        return self.err == 0;
    }
};

/// SBI Extension Identifiers (EID).
pub const Eid = struct {
    /// Legacy SBI single-byte console output.
    pub const legacy_console_putchar: usize = 0x01;
    /// Legacy SBI power-off request.
    pub const legacy_shutdown: usize = 0x08;
    /// SBI base extension for version and feature discovery.
    pub const base: usize = 0x10;
    /// SBI timer programming extension.
    pub const time: usize = 0x5449_4D45; // "TIME"
    /// SBI interprocessor interrupt extension.
    pub const spi: usize = 0x0073_5049; // "sPI"
    /// SBI remote fence extension.
    pub const rfnc: usize = 0x5246_4E43; // "RFNC"
    /// SBI hart state management extension.
    pub const hsm: usize = 0x0048_534D; // "HSM"
    /// SBI system reset extension.
    pub const srst: usize = 0x5352_5354; // "SRST"
    /// SBI debug console extension.
    pub const dbcn: usize = 0x4442_434E; // "DBCN"
};

/// System reset types for the SBI SRST extension.
pub const ResetType = enum(u32) {
    shutdown = 0x0000_0000,
    cold_reboot = 0x0000_0001,
    warm_reboot = 0x0000_0002,
};

/// System reset reasons for the SBI SRST extension.
pub const ResetReason = enum(u32) {
    no_reason = 0x0000_0000,
    system_failure = 0x0000_0001,
};

/// Invokes a generic SBI `ecall` following the RISC-V SBI calling convention.
pub inline fn call(
    eid: usize,
    fid: usize,
    arg0: usize,
    arg1: usize,
    arg2: usize,
    arg3: usize,
    arg4: usize,
    arg5: usize,
) SbiRet {
    var err_out: isize = undefined;
    var val_out: usize = undefined;
    asm volatile ("ecall"
        : [err] "={x10}" (err_out),
          [val] "={x11}" (val_out),
        : [a0] "{x10}" (arg0),
          [a1] "{x11}" (arg1),
          [a2] "{x12}" (arg2),
          [a3] "{x13}" (arg3),
          [a4] "{x14}" (arg4),
          [a5] "{x15}" (arg5),
          [a6] "{x16}" (fid),
          [a7] "{x17}" (eid),
        : .{ .memory = true });
    return .{ .err = err_out, .value = val_out };
}

/// Queries whether SBI extension `eid` is available on the running firmware.
pub fn probeExtension(eid: usize) bool {
    const ret = call(Eid.base, 3, eid, 0, 0, 0, 0, 0);
    return ret.isSuccess() and ret.value != 0;
}

/// Returns the SBI specification version (`major << 24 | minor`).
pub fn getSpecVersion() usize {
    return call(Eid.base, 0, 0, 0, 0, 0, 0, 0).value;
}

/// Programs the per-hart S-mode timer compare value (`stimecmp` / `mtimecmp`).
pub fn setTimer(stime_value: u64) SbiRet {
    return call(Eid.time, 0, stime_value, 0, 0, 0, 0, 0);
}

/// Sends a Supervisor Software Interrupt (IPI) to harts matching `hart_mask` starting at `hart_mask_base`.
pub fn sendIpi(hart_mask: usize, hart_mask_base: usize) SbiRet {
    return call(Eid.spi, 0, hart_mask, hart_mask_base, 0, 0, 0, 0);
}

/// Synchronize instruction fetch on all available harts after publishing code.
pub fn remoteFenceI() SbiRet {
    return call(Eid.rfnc, 0, 0, ~@as(usize, 0), 0, 0, 0, 0);
}

/// Executes a remote `sfence.vma` across harts matching `hart_mask` starting at `hart_mask_base`.
pub fn remoteSfenceVma(
    hart_mask: usize,
    hart_mask_base: usize,
    start_addr: usize,
    size: usize,
) SbiRet {
    return call(Eid.rfnc, 1, hart_mask, hart_mask_base, start_addr, size, 0, 0);
}

/// Writes a single byte via SBI Debug Console (DBCN), falling back to legacy console putchar.
pub fn debugConsoleWriteByte(byte: u8) void {
    const ret = call(Eid.dbcn, 2, byte, 0, 0, 0, 0, 0);
    if (!ret.isSuccess()) {
        _ = call(Eid.legacy_console_putchar, 0, byte, 0, 0, 0, 0, 0);
    }
}

/// Requests system shutdown or reboot via SBI SRST (falling back to legacy shutdown and `wfi`).
pub fn systemReset(reset_type: ResetType, reason: ResetReason) noreturn {
    _ = call(Eid.srst, 0, @backingInt(reset_type), @backingInt(reason), 0, 0, 0, 0);
    _ = call(Eid.legacy_shutdown, 0, 0, 0, 0, 0, 0, 0);
    while (true) {
        asm volatile ("wfi");
    }
}
