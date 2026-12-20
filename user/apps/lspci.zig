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

/// Lists bus, slot, function, hardware IDs and routed INTx interrupts.
pub fn main(args: []const [:0]const u8) u8 {
    if (args.len != 1) {
        cater.io.eprint("usage: lspci\n", .{});
        return 2;
    }
    var index: u64 = 0;
    while (true) : (index += 1) {
        var info: PciInfo = undefined;
        const rc = cater.native.pciInfo(index, &info);
        if (rc == 0) break;
        if (rc < 0) {
            cater.io.eprint("lspci: inventory read failed ({d})\n", .{rc});
            return 1;
        }
        cater.io.print("{x:0>2}:{x:0>2}.{d}  {x:0>4}:{x:0>4}  {s}", .{
            info.bus, info.slot, info.function, info.vendor, info.device, describe(info),
        });
        if (info.irq != 0) cater.io.print("  IRQ {d}", .{info.irq});
        cater.io.writeAll(1, "\n");
    }
    if (index == 0) cater.io.writeAll(1, "No PCI devices found\n");
    return 0;
}
