//! Layer 3 QEMU-only PCI assignment fixture. Only test-pci links this
//! module. The BSP resets the known devices after firmware handoff, before
//! driver initialization, with DMA and memory decoding quiescent.

const options = @import("build_options");
const log = @import("../../core/diagnostics/log.zig");
const PciInfo = @import("cater_abi").native.PciInfo;

fn target(info: PciInfo) bool {
    if (info.vendor != 0x1af4 or info.header_type != 0) return false;
    return info.device == 0x1041 or info.device == 0x1042 or info.device == 0x1044;
}

fn bridge(info: PciInfo) bool {
    return info.header_type == 1 and
        ((info.vendor == 0x1b36 and info.device == 0x000c) or
            (info.vendor == 0x104c and (info.device == 0x8232 or info.device == 0x8233)));
}

fn retained(info: PciInfo) bool {
    return info.bus == 0 and info.slot == 7 and info.function == 0 and
        info.vendor == 0x1b36 and info.device == 0x000c;
}

// The soldered Q35 LPC, SATA and SMBus functions remain firmware-owned.
// Never clear their decoders or accept an arbitrary device at the same slot.
fn chipset(info: PciInfo) bool {
    if (info.bus != 0 or info.slot != 31 or info.vendor != 0x8086 or info.header_type != 0) return false;
    return switch (info.function) {
        0 => info.device == 0x2918,
        2 => info.device == 0x2922,
        3 => info.device == 0x2930,
        else => false,
    };
}

/// Reproduce missing firmware allocations on the real emulated PCI bus.
/// Only the test topology may enter this path. Leave display BARs intact.
pub fn clear(devices: anytype) !void {
    if (!options.ktest or !options.pci_assignment) @compileError("PCI fixture requires the dedicated test image");
    var disks: usize = 0;
    var nics: usize = 0;
    var ports: usize = 0;
    var reserved: usize = 0;
    for (devices) |device| {
        const info = device.entry.info;
        if (target(info)) {
            if (info.device == 0x1042) disks += 1;
            if (info.device == 0x1041) nics += 1;
        } else if (bridge(info)) {
            if (device.bus_before != null) return error.UnexpectedPciFixture;
            if (retained(info)) {
                reserved += 1;
            } else ports += 1;
        } else if (info.bus != 0 or (!chipset(info) and info.class_code != 3 and !(info.class_code == 6 and info.subclass == 0))) {
            return error.UnexpectedPciFixture;
        }
    }
    if (disks != 2 or nics != 1 or (ports != 0 and ports != 3) or reserved != @intFromBool(ports == 3)) return error.UnexpectedPciFixture;

    var cleared: usize = 0;
    for (devices) |device| {
        if (!target(device.entry.info)) continue;
        const cfg = device.config;
        cfg.write(u16, 4, cfg.read(u16, 4) & ~@as(u16, 7));
        if (cfg.read(u16, 4) & 7 != 0) return error.DecodeActive;
        var offset: u8 = 0x10;
        while (offset < 0x28) : (offset += 4) {
            const low = cfg.read(u32, offset);
            if (low & 1 != 0) continue;
            const wide = low & 6 == 4;
            if (wide and offset == 0x24) return error.InvalidBar;
            const high = if (wide) cfg.read(u32, offset + 4) else 0;
            if (low & 0xfffffff0 != 0 or high != 0) {
                if (wide) cfg.write(u32, offset + 4, 0);
                cfg.write(u32, offset, low & 15);
                if (cfg.read(u32, offset) & 0xfffffff0 != 0 or
                    (wide and cfg.read(u32, offset + 4) != 0)) return error.FixtureResetFailed;
                cleared += 1;
            }
            if (wide) offset += 4;
        }
    }
    // Clear from the leaves up. After a parent's numbers are gone
    // configuration transactions no longer reach the secondary bus.
    var i = devices.len;
    while (i != 0) {
        i -= 1;
        const device = devices[i];
        if (!bridge(device.entry.info) or retained(device.entry.info)) continue;
        const cfg = device.config;
        cfg.write(u16, 4, cfg.read(u16, 4) & ~@as(u16, 7));
        if (cfg.read(u16, 4) & 7 != 0) return error.DecodeActive;
        cfg.write(u32, 0x20, 0xfff0);
        const kind = cfg.read(u32, 0x24) & 0x00010001;
        if (kind != 0) {
            cfg.write(u32, 0x28, 0);
            cfg.write(u32, 0x2c, 0);
        }
        cfg.write(u32, 0x24, 0xfff0 | kind);
        if (cfg.read(u32, 0x20) != 0xfff0 or cfg.read(u32, 0x24) != (0xfff0 | kind)) return error.FixtureResetFailed;
        const high = cfg.read(u32, 0x18) & 0xff000000;
        cfg.write(u32, 0x18, high);
        if (cfg.read(u32, 0x18) != high) return error.FixtureResetFailed;
    }
    log.info(.pci, "PCI fixture cleared={d} ports={d}", .{ cleared, ports });
}
