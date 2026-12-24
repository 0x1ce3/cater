//! Layer 3 serial discovery. The BSP initializes the selected UART before
//! enabling interrupts. Its register mapping and VTable remain immutable.

const fdt = @import("../bus/fdt.zig");
const kernel = @import("../../memory/kernel_space.zig");
const domain = @import("../bus/irq_layout.zig");
const SerialDevice = @import("serial.zig").SerialDevice;
const Ns16550a = @import("ns16550a.zig").Ns16550a;
const Pl011 = @import("pl011.zig").Pl011;

var uart: union(enum) { ns: Ns16550a, pl: Pl011 } = undefined;
var device: ?SerialDevice = null;
var source: ?u32 = null;

/// Probe the standard ISA serial resources before MMIO is available.
pub fn probeIsa() bool {
    if (@import("../../hal/hal.zig").Port == void) return false;
    for ([_]u16{ 0x3f8, 0x2f8 }, [_]u32{ 4, 3 }) |base, irq| {
        uart = .{ .ns = Ns16550a.probePort(base, irq) orelse continue };
        source = irq;
        device = uart.ns.asSerialDevice();
        return true;
    }
    return false;
}

/// Map the first supported UART. Polling output works without an IRQ route.
pub fn activate(tree: fdt.DeviceTree, routing: domain.Routing) !?[]const u8 {
    const dw = tree.consoleNode("snps,dw-apb-uart");
    const legacy = dw orelse tree.findFirstCompatible(&.{ "ns16550a", "ns16550" });
    const node = legacy orelse tree.nextCompatible(null, "arm,pl011") orelse return null;
    const reg = try tree.readFirstReg(node);
    if (dw != null and (tree.single(node, "reg-shift") != 2 or tree.single(node, "reg-io-width") != 4 or
        reg.size < 128 or !reg.phys_base.isAligned(4))) return error.InvalidUart;
    if (reg.size < 8 or (legacy == null and (reg.size < 0x48 or !reg.phys_base.isAligned(4)))) return error.InvalidUart;
    const base = try kernel.mapMmio(reg.phys_base, reg.size);
    source = tree.readInterrupt(node, routing);
    if (legacy != null) {
        uart = .{ .ns = Ns16550a.discover(reg.phys_base, reg.size, source) };
        uart.ns.designware = dw != null;
        uart.ns.activateMmio(base);
        device = uart.ns.asSerialDevice();
        return if (dw != null) "DW APB" else "NS16550A";
    }
    uart = .{ .pl = undefined };
    device = uart.pl.activate(base);
    return "PL011";
}

/// Console sink called under the log lock or during emergency output.
pub fn writeByte(byte: u8) void {
    if (device) |port| port.writeByte(byte);
}

/// Enable reception after initializing the interrupt fabric.
pub fn enableRx() ?u32 {
    const port = device orelse return null;
    const irq = source orelse return null;
    port.enableRx();
    return irq;
}

/// Drain bounded bursts on the target CPU before completing a shared line.
pub fn handleIrq(id: u32, comptime receive: fn (u8) void) bool {
    if (source != id) return false;
    const port = device orelse return false;
    for (0..64) |_| receive(port.readByte() orelse break);
    return true;
}
