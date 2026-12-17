//! Layer 3 Executive Subsystem registry contract.
//!
//! Defines the uniform lifecycle and service-endpoint interface through which
//! modular in-kernel executive services (planned Phase 2 VFS, VirtIO block/net
//! hosts, device managers) register into Cater without coupling directly to
//! Layer 1/2 internals.

const log = @import("../ke/log.zig");
const channel = @import("../ipc/channel.zig");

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

/// Registers an in-kernel executive subsystem into the Layer 3 registry.
pub fn register(sub: ExecutiveSubsystem) error{RegistryFull}!void {
    if (registered_count >= max_subsystems) return error.RegistryFull;
    registry[registered_count] = sub;
    registered_count += 1;
}

/// Initializes all registered executive subsystems in registration order.
pub fn initAll() void {
    // Register the built-in placeholder VFS executive contract ready for Phase 2 implementation.
    register(.{
        .name = "vfs-contract",
        .version = "0.1.0-stub",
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

/// Returns the number of registered executive subsystems.
pub fn count() usize {
    return registered_count;
}
