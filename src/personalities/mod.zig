//! Layer 4 Syscall ABI Personality dispatch boundary.
//!
//! Decouples userspace syscall numbering and ABI marshaling from Layer 2/3
//! kernel primitives, enabling multiple coexisting ABI personalities:
//!   - `.cater_native`: First-class Object/Capability Handle & Channel ABI
//!   - `.posix_linux`:  Planned Linux RISC-V/POSIX compatibility personality

const log = @import("../ke/log.zig");

/// Supported syscall ABI personality identifiers.
pub const AbiKind = enum(u8) {
    cater_native = 0,
    posix_linux = 1,
};

/// Architecture-neutral syscall argument tuple unpacked from `TrapFrame`.
pub const SyscallArgs = struct {
    number: u64,
    args: [6]u64,
};

/// Architecture-neutral syscall return status/value.
pub const SyscallResult = struct {
    status: i64,
    value: u64 = 0,
};

/// Dispatch table descriptor registered by an ABI personality implementation.
pub const PersonalityDescriptor = struct {
    kind: AbiKind,
    name: []const u8,
    dispatch: *const fn (args: SyscallArgs) SyscallResult,
};

const personalities = [_]PersonalityDescriptor{
    .{
        .kind = .cater_native,
        .name = "cater-native-abi",
        .dispatch = dispatchNativeStub,
    },
    .{
        .kind = .posix_linux,
        .name = "posix-linux-abi (planned)",
        .dispatch = dispatchPosixStub,
    },
};

/// Initializes and logs available Layer 4 ABI personalities.
pub fn init() void {
    for (personalities) |p| {
        log.info(.boot, "ABI personality registered: {s} (id={d})", .{ p.name, @backingInt(p.kind) });
    }
}

/// Dispatches a syscall under `kind` (invoked by U-mode trap handlers in Phase 2+).
pub fn dispatch(kind: AbiKind, args: SyscallArgs) SyscallResult {
    return personalities[@backingInt(kind)].dispatch(args);
}

fn dispatchNativeStub(_: SyscallArgs) SyscallResult {
    return .{ .status = -38 }; // -ENOSYS until Phase 2 U-mode transition
}

fn dispatchPosixStub(_: SyscallArgs) SyscallResult {
    return .{ .status = -38 }; // -ENOSYS until Phase 2 POSIX layer
}
