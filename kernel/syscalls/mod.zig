//! Layer 4 Dual Syscall ABI Personality dispatch boundary.
//!
//! Decouples userspace syscall numbering and ABI marshaling from Layer 2/3
//! kernel primitives, routing user traps cleanly to two coexisting
//! personalities:
//!   - `posix`  (`<  0xCA7E_0000`): Upstream Linux POSIX ABI
//!   - `native` (`>= 0xCA7E_0000`): Cater Native Object/Capability/IPC ABI

const hal = @import("../hal/hal.zig");
const log = @import("../core/diagnostics/log.zig");
const native_abi = @import("cater_abi").native;
const proc_mod = @import("../process/process.zig");

/// Linux ABI dispatcher for the selected guest architecture.
pub const posix = @import("linux/mod.zig");
/// Cater Native ABI dispatcher for capability operations.
pub const native = @import("native/mod.zig");

/// Supported syscall ABI personality identifiers.
pub const AbiKind = enum(u8) {
    cater_native = 0,
    posix_linux = 1,
};

/// Initializes and logs active Layer 4 ABI personalities.
pub fn init() void {
    log.info(.boot, "ABI personality active: cater-native-abi (0x{x:0>8}+)", .{native_abi.syscall_base});
    log.info(.boot, "ABI personality active: posix-linux-abi ({s})", .{hal.machine_name});
}

/// Set the user return PC before fork copies or exec replaces the frame.
pub fn handleUserSyscall(frame_opaque: *anyopaque) void {
    const frame: *hal.Trap.TrapFrame = @ptrCast(@alignCast(frame_opaque));
    hal.Trap.advanceSyscallPc(frame);

    const proc = proc_mod.current() orelse @panic("user syscall without active process");
    const nr = hal.Trap.syscallNumber(frame);
    const args = hal.Trap.syscallArgs(frame);

    hal.Cpu.enableIrq();
    defer hal.Cpu.disableIrq();

    if (nr >= native_abi.syscall_base) {
        const res = native.dispatch(proc, nr, args);
        hal.Trap.setSyscallResult(frame, res);
    } else {
        const call = @import("cater_abi").linux_call.decode(nr, args);
        if (posix.dispatch(proc, frame, call)) |res| {
            @import("linux/signals.zig").finish(proc, call.nr, call.args, res);
            hal.Trap.setSyscallResult(frame, res);
        }
    }
}
