//! Layer 3 PL011 UART. Boot retains the firmware baud rate. One CPU drains
//! receive data, and the console lock serializes ordinary output.

const hal = @import("../../hal/hal.zig");
const addr = @import("../../memory/addr.zig");
const SerialDevice = @import("serial.zig").SerialDevice;

const data = 0;
const flags = 0x18;
const line = 0x2c;
const control = 0x30;
const mask = 0x38;
const clear = 0x44;

/// PL011 registers live for the lifetime of the selected serial device.
pub const Pl011 = struct {
    base: addr.VirtAddr,

    fn read(self: *const Pl011, offset: usize) u32 {
        const reg: *const volatile u32 = self.base.add(offset).toPtr(u32);
        const value = reg.*;
        hal.Cpu.ioBarrier();
        return value;
    }

    fn write(self: *const Pl011, offset: usize, value: u32) void {
        const reg: *volatile u32 = self.base.add(offset).toPtr(u32);
        hal.Cpu.ioBarrier();
        reg.* = value;
    }

    /// Use 8N1 with one-byte RX so short interactive input triggers an IRQ.
    pub fn activate(self: *Pl011, base: addr.VirtAddr) SerialDevice {
        self.base = base;
        self.write(mask, 0);
        self.write(clear, 0x7ff);
        self.write(line, 3 << 5);
        self.write(control, 0x301);
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: SerialDevice.VTable = .{ .writeByte = put, .readByte = get, .enableRx = enable };

    fn enable(ctx: *anyopaque) void {
        const self: *Pl011 = @ptrCast(@alignCast(ctx));
        self.write(mask, (1 << 4) | (1 << 6));
    }

    fn put(ctx: *anyopaque, byte: u8) void {
        const self: *Pl011 = @ptrCast(@alignCast(ctx));
        while (self.read(flags) & 0x20 != 0) hal.Cpu.pause();
        self.write(data, byte);
    }

    fn get(ctx: *anyopaque) ?u8 {
        const self: *Pl011 = @ptrCast(@alignCast(ctx));
        if (self.read(flags) & 0x10 != 0) return null;
        return @truncate(self.read(data));
    }
};
