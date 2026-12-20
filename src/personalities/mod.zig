//! Layer 4 Dual Syscall ABI Personality dispatch boundary.
//!
//! Decouples userspace syscall numbering and ABI marshaling from Layer 2/3
//! kernel primitives, routing U-mode `ecall` traps cleanly to two coexisting
//! personalities:
//!   - `posix`  (`<  0xCA7E_0000`): Upstream Linux `riscv64` POSIX ABI
//!   - `native` (`>= 0xCA7E_0000`): Cater Native Object/Capability/IPC ABI

const hal = @import("../hal/hal.zig");
const log = @import("../ke/log.zig");
const native_abi = @import("../abi/native.zig");
const proc_mod = @import("../subsystems/proc/process.zig");

pub const posix = @import("posix.zig");
pub const native = @import("native.zig");

/// Supported syscall ABI personality identifiers.
pub const AbiKind = enum(u8) {
    cater_native = 0,
    posix_linux = 1,
};

/// Initializes and logs active Layer 4 ABI personalities.
pub fn init() void {
    log.info(.boot, "ABI personality active: cater-native-abi (0x{x:0>8}+)", .{native_abi.syscall_base});
    log.info(.boot, "ABI personality active: posix-linux-abi (riscv64 asm-generic)", .{});
}

/// Upward HAL trap hook invoked on every hardware U-mode `ecall`.
///
/// Advances `sepc` past the 4-byte `ecall` instruction BEFORE dispatching so
/// `fork` children resume at the next instruction and `execve` can replace `sepc`
/// cleanly, then enables interrupts while running in normal kernel thread context.
pub fn handleUserSyscall(frame_opaque: *anyopaque) void {
    const frame: *hal.Trap.TrapFrame = @ptrCast(@alignCast(frame_opaque));
    hal.Trap.advanceSyscallPc(frame);

    const proc = proc_mod.current() orelse @panic("U-mode ecall without active Process");
    const nr = hal.Trap.syscallNumber(frame);
    const args = hal.Trap.syscallArgs(frame);

    hal.Cpu.enableIrq();
    defer hal.Cpu.disableIrq();

    if (nr >= native_abi.syscall_base) {
        const res = native.dispatch(proc, nr, args);
        hal.Trap.setSyscallResult(frame, res);
    } else {
        if (posix.dispatch(proc, frame, nr, args)) |res| {
            @import("signals.zig").finish(proc, nr, args, res);
            hal.Trap.setSyscallResult(frame, res);
        }
    }
}
