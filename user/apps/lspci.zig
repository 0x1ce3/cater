//! Userspace PCI inventory viewer. Each call copies one immutable record.
//! No device mappings or privileged configuration access are required.

const cater = @import("cater");
const PciInfo = cater.abi.native.PciInfo;

fn describe(info: PciInfo) []const u8 {
    if (info.vendor == 0x1af4) switch (info.device) {
        0x1041 => return "VirtIO network",
        0x1042 => return "VirtIO block",
        0x1044 => return "VirtIO entropy",
        else => {},
    };
    return switch (info.class_code) {
        0x01 => "Storage controller",
        0x02 => "Network controller",
        0x03 => "Display controller",
        0x06 => switch (info.subclass) {
            0 => "Host bridge",
            4 => "PCI bridge",
            else => "Bridge",
        },
        else => "PCI device",
    };
}

fn usage() u8 {
    cater.io.eprint("usage: lspci [-v] [-s bb:ss.f]\n", .{});
    return 2;
}

fn showInterrupt(info: PciInfo, irq: cater.abi.native.PciInterrupt) void {
    switch (irq.mode) {
        .unbound => return,
        .polling => cater.io.writeAll(1, "  Interrupts disabled (polling)\n"),
        .intx => cater.io.print("  INTx IRQ {d} ({s})\n", .{ irq.source, irq.fallback.name() }),
        .msix => {
            cater.io.print("  MSI-X IRQ {d} queue {d} vector {d} of {d}", .{ irq.source, irq.queue, irq.vector, irq.vectors });
            if (info.irq != 0) cater.io.print("  INTx {d} disabled", .{info.irq});
            cater.io.writeAll(1, "\n");
        },
    }
}

fn showResources(index: u64, info: PciInfo) bool {
    const Resources = cater.abi.native.PciResources;
    var res: Resources = .{};
    if (cater.native.pciResources(index, &res) != 1) return false;
    if (res.flags & Resources.valid == 0) {
        cater.io.writeAll(1, "  Resource validation failed\n");
        return false;
    }
    if (info.header_type == 1) {
        if (res.secondary == 0) {
            cater.io.writeAll(1, "  No secondary bus\n");
        } else {
            cater.io.print("  Buses {x:0>2}-{x:0>2} {s}\n", .{ res.secondary, res.subordinate, origin(res.flags & Resources.bus_assigned != 0) });
        }
        if (res.memory_window != 0)
            cater.io.print("  Memory window {d} bytes {s}\n", .{ res.memory_window, origin(res.flags & Resources.memory_changed != 0) });
        if (res.prefetch_window != 0)
            cater.io.print("  Prefetch window {d} bytes {s} {s}\n", .{ res.prefetch_window, width(res.flags & Resources.prefetch_wide != 0), origin(res.flags & Resources.prefetch_changed != 0) });
    }
    for (res.bars, 0..) |size, slot| {
        if (size == 0) continue;
        const bit = @as(u8, 1) << @intCast(slot);
        const owner: []const u8 = if (res.pending & bit != 0) "unassigned" else origin(res.assigned & bit != 0);
        cater.io.print("  BAR{d} {s} {d} bytes{s} {s}\n", .{
            slot,                                                                  width(res.wide & bit != 0), size,
            if (res.prefetch & bit != 0) @as([]const u8, " prefetchable") else "", owner,
        });
    }
    if (res.rom != 0) cater.io.print("  Reserved ROM {d} bytes\n", .{res.rom});
    return true;
}

fn width(wide: bool) []const u8 {
    return if (wide) "mem64" else "mem32";
}

fn origin(changed: bool) []const u8 {
    return if (changed) "kernel" else "firmware";
}

/// List PCI functions and optionally their memory decoder assignments.
pub fn main(args: []const [:0]const u8) u8 {
    const eql = @import("std").mem.eql;
    var verbose = false;
    var filter: ?cater.pci.Location = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (!verbose and eql(u8, args[i], "-v")) {
            verbose = true;
        } else if (filter == null and eql(u8, args[i], "-s")) {
            i += 1;
            if (i == args.len) return usage();
            filter = cater.pci.Location.parse(args[i]) orelse return usage();
        } else return usage();
    }
    var found = false;
    var ok = true;
    var index: u64 = 0;
    while (true) : (index += 1) {
        var info: PciInfo = undefined;
        const rc = cater.native.pciInfo(index, &info);
        if (rc == 0) break;
        if (rc < 0) {
            cater.io.eprint("lspci: inventory read failed ({d})\n", .{rc});
            return 1;
        }
        if (filter) |location| if (!location.matches(info)) continue;
        found = true;
        var irq: cater.abi.native.PciInterrupt = .{};
        if (cater.native.pciInterrupt(index, &irq) != 1) {
            cater.io.writeAll(2, "lspci: interrupt query failed\n");
            return 1;
        }
        cater.io.print("{x:0>2}:{x:0>2}.{d}  {x:0>4}:{x:0>4}  {s}", .{
            info.bus, info.slot, info.function, info.vendor, info.device, describe(info),
        });
        if (irq.source != 0) {
            cater.io.print("  IRQ {d}", .{irq.source});
        } else if (info.irq != 0) cater.io.print("  Pin IRQ {d}", .{info.irq});
        cater.io.writeAll(1, "\n");
        if (verbose) {
            showInterrupt(info, irq);
            if (!showResources(index, info)) ok = false;
        }
    }
    if (!found and filter != null) {
        cater.io.eprint("lspci: device not found\n", .{});
        return 1;
    }
    if (!found) cater.io.writeAll(1, "No PCI devices found\n");
    return if (ok) 0 else 1;
}
