//! BSP discovery of block, network and entropy devices on both transports.
//! Device records remain on the bootstrap stack until the services start.

const std = @import("std");
const build_options = @import("build_options");
const Board = @import("../drivers/platform.zig").Board;
const log = @import("../core/diagnostics/log.zig");
const virtio_mmio = @import("../drivers/bus/virtio_mmio.zig");
const virtio_pci = @import("../drivers/bus/virtio_pci.zig");
const virtio_net = @import("../drivers/net/virtio_net.zig");
const ethernet = @import("../drivers/net/device.zig");
const virtio_blk = @import("../drivers/block/virtio_blk.zig");
const rng = @import("../drivers/entropy/device.zig");
const virtio_rng = @import("../drivers/entropy/virtio_rng.zig");
const interrupts = @import("../drivers/irq/platform.zig");

/// One boot's probed endpoints, before IRQ handlers can consume them.
pub const Devices = struct {
    drives: virtio_blk.Drives,
    nics: [@import("cater_abi").net_link.capacity]ethernet.Device,
    nic_count: usize,
    entropy: ?rng.Device,
};

/// Claim only devices with an available transport and interrupt route.
pub fn discover(board: *const Board, allocator: std.mem.Allocator) Devices {
    var drives: virtio_blk.Drives = .{};
    var nics: [@import("cater_abi").net_link.capacity]ethernet.Device = undefined;
    var nic_count: usize = 0;
    var entropy: ?rng.Device = null;
    if (board.tree) |dt| {
        var slots = virtio_mmio.Iterator{ .tree = dt, .domain = interrupts.routing() };
        while (slots.next()) |regs| {
            if (regs.id == 1 and nic_count < nics.len and interrupts.controller() != null) {
                if (virtio_net.probe(.{ .mmio = regs }, regs.irq, allocator)) |dev| {
                    nics[nic_count] = dev;
                    nic_count += 1;
                }
            }
            if (regs.id == 2) _ = drives.probe(.{ .mmio = regs }, allocator);
            if (regs.id == 4 and entropy == null and interrupts.controller() != null)
                entropy = virtio_rng.probe(.{ .mmio = regs }, regs.irq, allocator);
        }
    }
    if (board.pciHost(allocator)) |host| {
        var bus = host;
        bus.prepare(build_options.pci_assignment) catch |err| log.warn(.pci, "PCI resource validation failed ({s})", .{@errorName(err)});
        var messages = interrupts.messages(bus.msi_parent);
        while (bus.next()) |ep| {
            const id = virtio_pci.deviceId(ep) orelse continue;
            if (id == 1 and (nic_count == nics.len or interrupts.controller() == null)) continue;
            if (id == 4 and (entropy != null or interrupts.controller() == null)) continue;
            defer messages.cancel();
            const regs = virtio_pci.Registers.init(ep, &messages) catch |err| {
                log.warn(.pci, "Skipping VirtIO device {x} ({s})", .{ ep.device, @errorName(err) });
                continue;
            };
            if (id == 1) {
                if (virtio_net.probe(.{ .pci = regs }, ep.irq, allocator)) |dev| {
                    regs.describe(ep, dev.irq);
                    messages.commit(dev.irq);
                    nics[nic_count] = dev;
                    nic_count += 1;
                }
            }
            if (id == 2 and drives.probe(.{ .pci = regs }, allocator)) regs.describe(ep, null);
            if (id == 4) {
                entropy = virtio_rng.probe(.{ .pci = regs }, ep.irq, allocator);
                if (entropy) |dev| {
                    regs.describe(ep, dev.irq);
                    messages.commit(dev.irq);
                }
            }
        }
        bus.publish();
    }

    return .{ .drives = drives, .nics = nics, .nic_count = nic_count, .entropy = entropy };
}
