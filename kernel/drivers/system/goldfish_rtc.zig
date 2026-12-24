//! Layer 3 Goldfish real-time clock. The BSP maps enabled FDT nodes. The
//! clock service serializes ordered register reads. No register is written.

const fdt = @import("../bus/fdt.zig");
const kernel = @import("../../memory/kernel_space.zig");
const hal = @import("../../hal/hal.zig");
const Device = @import("rtc.zig").Device;

/// Discover a readable clock without assuming a board address.
pub fn probe(tree: fdt.DeviceTree) ?Device {
    var cursor: ?c_int = null;
    while (tree.nextCompatible(cursor, "google,goldfish-rtc")) |node| {
        cursor = node;
        const reg = tree.readFirstReg(node) catch continue;
        if (reg.size < 8 or !reg.phys_base.isAligned(4)) continue;
        const base = kernel.mapMmio(reg.phys_base, 8) catch continue;
        return .{ .context = @ptrFromInt(base.value), .sample = sample };
    }
    return null;
}

fn sample(context: *anyopaque) u64 {
    const registers: [*]volatile u32 = @ptrCast(@alignCast(context));
    // TIME_LOW latches the high word. Keep this order across callers too.
    const lower = registers[0];
    hal.Cpu.ioBarrier();
    const upper = registers[1];
    hal.Cpu.ioBarrier();
    return (@as(u64, upper) << 32) | lower;
}
