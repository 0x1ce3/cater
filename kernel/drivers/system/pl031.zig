//! Layer 3 PrimeCell real-time clock. The BSP retains the read-only data
//! register mapping. The shared clock service serializes samples.

const fdt = @import("../bus/fdt.zig");
const kernel = @import("../../memory/kernel_space.zig");
const Device = @import("rtc.zig").Device;

/// The PL031 data register contains whole seconds since the Unix epoch.
pub fn probe(tree: fdt.DeviceTree) ?Device {
    const node = tree.nextCompatible(null, "arm,pl031") orelse return null;
    const reg = tree.readFirstReg(node) catch return null;
    if (reg.size < 4 or !reg.phys_base.isAligned(4)) return null;
    const base = kernel.mapMmio(reg.phys_base, 4) catch return null;
    return .{ .context = base.toPtr(u32), .sample = sample };
}

fn sample(context: *anyopaque) u64 {
    const seconds: *const volatile u32 = @ptrCast(@alignCast(context));
    return @as(u64, seconds.*) * 1_000_000_000;
}
