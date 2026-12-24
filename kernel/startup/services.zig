//! Layer 3 Executive Subsystem registry contract.
//!
//! Defines the uniform lifecycle and service-endpoint interface through which
//! modular in-kernel executive services (planned Phase 2 VFS, VirtIO block/net
//! hosts, device managers) register into Cater without coupling directly to
//! Layer 1/2 internals.

const boot_info = @import("../boot/boot_info.zig");
const log = @import("../core/diagnostics/log.zig");
const channel = @import("../ipc/channel.zig");
/// Ethernet and IPv4 service for the primary network device.
pub const net = @import("../net/mod.zig");
/// Serial input discipline and controlling terminal.
pub const terminal = @import("../tty/console.zig");
/// Shared entropy source for the loader, device files and syscall ABIs.
pub const entropy = @import("../drivers/entropy/service.zig");
/// Filesystem and descriptor services.
pub const vfs = @import("../fs/vfs/mod.zig");
pub const proc = struct {
    pub const fd_table = @import("../process/fd_table.zig");
    pub const elf_loader = @import("../process/elf_loader.zig");
    pub const process = @import("../process/process.zig");
};

/// Maximum in-kernel executive subsystems registered simultaneously.
pub const max_subsystems: usize = 16;

/// Lifecycle descriptor implemented by every in-kernel executive subsystem.
pub const ExecutiveSubsystem = struct {
    name: []const u8,
    version: []const u8,
    init_fn: ?*const fn () anyerror!void = null,
    service_endpoint: ?*channel.Channel = null,
};

var registry: [max_subsystems]?ExecutiveSubsystem = @splat(null);
var registered_count: usize = 0;
var saved_boot_info: ?*const boot_info.BootInfo = null;

/// Registers an in-kernel executive subsystem into the Layer 3 registry.
pub fn register(sub: ExecutiveSubsystem) error{RegistryFull}!void {
    if (registered_count >= max_subsystems) return error.RegistryFull;
    registry[registered_count] = sub;
    registered_count += 1;
}

/// Initializes all registered executive subsystems (including VFS) using `info`.
pub fn initAll(info: *const boot_info.BootInfo) void {
    saved_boot_info = info;
    register(.{
        .name = "vfs-executive",
        .version = "0.2.0",
        .init_fn = initVfsThunk,
    }) catch {};

    for (0..registered_count) |i| {
        const sub = registry[i] orelse continue;
        if (sub.init_fn) |f| {
            f() catch |e| {
                log.err(.boot, "Executive subsystem '{s}' failed init: {s}", .{ sub.name, @errorName(e) });
                continue;
            };
        }
        log.info(.boot, "Executive subsystem ready: {s} ({s})", .{ sub.name, sub.version });
    }
}

fn initVfsThunk() anyerror!void {
    const info = saved_boot_info orelse return error.NotFound;
    try vfs.initFromBootInfo(info);
}

/// Returns the number of registered executive subsystems.
pub fn count() usize {
    return registered_count;
}
